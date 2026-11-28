import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'lan_sync_snapshot.dart';

const _protocol = 'DA-LAN2';
const _discoveryPort = 42136;
const _transferTimeout = Duration(seconds: 45);

Uint8List _randomBytes(int count) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(count, (_) => random.nextInt(256)));
}

bool _localAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final bytes = address.rawAddress;
  return address.isLoopback ||
      bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254);
}

/// 局域网发现结果，仅包含设备名称和连接地址，不含数据或密钥。
class LanSyncDevice {
  const LanSyncDevice({
    required this.name,
    required this.host,
    required this.port,
  });
  final String name;
  final String host;
  final int port;
}

// 每次传输使用独立的临时 ECDH 密钥；发现广播不携带密钥。
AsymmetricKeyPair<ECPublicKey, ECPrivateKey> _newKeyPair() {
  final random = FortunaRandom()..seed(KeyParameter(_randomBytes(32)));
  return (ECKeyGenerator()..init(
        ParametersWithRandom(
          ECKeyGeneratorParameters(ECDomainParameters('prime256v1')),
          random,
        ),
      ))
      .generateKeyPair();
}

Uint8List _deriveKey(
  ECPrivateKey privateKey,
  Uint8List peer,
  Uint8List request,
  Uint8List response,
) {
  if (peer.length != 33 || (peer[0] != 2 && peer[0] != 3)) {
    throw const FormatException();
  }
  final params = privateKey.parameters!;
  final point = params.curve.decodePoint(peer);
  if (point == null || point.isInfinity) throw const FormatException();
  final agreement = ECDHBasicAgreement()..init(privateKey);
  var shared = agreement.calculateAgreement(ECPublicKey(point, params));
  final secret = Uint8List(32);
  for (var i = 31; i >= 0; i--) {
    secret[i] = (shared & BigInt.from(255)).toInt();
    shared >>= 8;
  }
  final kdf = HKDFKeyDerivator(SHA256Digest())
    ..init(
      HkdfParameters(
        secret,
        32,
        null,
        Uint8List.fromList([
          ...utf8.encode(_protocol),
          ...request,
          ...response,
        ]),
      ),
    );
  final key = Uint8List(32);
  kdf.deriveKey(null, 0, key, 0);
  return key;
}

Uint8List _seal(List<int> message, Uint8List key, String purpose) {
  final nonce = _randomBytes(12);
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(
        KeyParameter(key),
        128,
        nonce,
        Uint8List.fromList(utf8.encode('$_protocol:$purpose')),
      ),
    );
  return Uint8List.fromList([
    ...nonce,
    ...cipher.process(Uint8List.fromList(message)),
  ]);
}

Uint8List _open(List<int> packet, Uint8List key, String purpose) {
  try {
    if (packet.length < 28) throw const FormatException();
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(key),
          128,
          Uint8List.fromList(packet.sublist(0, 12)),
          Uint8List.fromList(utf8.encode('$_protocol:$purpose')),
        ),
      );
    return cipher.process(Uint8List.fromList(packet.sublist(12)));
  } catch (_) {
    throw const LanSyncException('传输校验失败，未修改本机数据');
  }
}

/// 长度前缀分帧，避免 TCP 分包、提前断开或超大数据被当成完整快照。
class _Channel {
  _Channel(this.socket) : _reader = StreamIterator(socket);
  final Socket socket;
  final StreamIterator<Uint8List> _reader;
  List<int> _chunk = const [];
  int _offset = 0;

  Future<Uint8List> _read(int count) async {
    final buffer = BytesBuilder(copy: false);
    while (buffer.length < count) {
      if (_offset == _chunk.length) {
        if (!await _reader.moveNext()) {
          throw const LanSyncException('连接已中断，未修改本机数据');
        }
        _chunk = _reader.current;
        _offset = 0;
      }
      final size = min(count - buffer.length, _chunk.length - _offset);
      buffer.add(_chunk.sublist(_offset, _offset + size));
      _offset += size;
    }
    return buffer.takeBytes();
  }

  Future<Uint8List> readFrame({
    int limit = LanSyncSnapshot.maxBytes + 1024,
  }) async {
    final header = await _read(4);
    final size = ByteData.sublistView(header).getUint32(0);
    if (size < 28 || size > limit) {
      throw const LanSyncException('收到的数据大小异常，未修改本机数据');
    }
    return _read(size);
  }

  Future<void> send(List<int> packet) async {
    final header = ByteData(4)..setUint32(0, packet.length);
    socket.add(header.buffer.asUint8List());
    socket.add(packet);
    await socket.flush();
  }

  Future<void> close() async {
    socket.destroy();
    await _reader.cancel();
  }
}

class LanSyncShare {
  LanSyncShare._(
    this._server,
    this._discovery,
    this.addresses,
    this.name,
    this._data, {
    this.onSent,
    this.onExpired,
    required Duration lifetime,
  }) {
    _server.listen(_accept, onError: (_) => unawaited(close()));
    _discovery.listen(_answerDiscovery, onError: (_) => unawaited(close()));
    _expiry = Timer(lifetime, () {
      unawaited(close());
      onExpired?.call();
    });
  }

  final ServerSocket _server;
  final RawDatagramSocket _discovery;
  final List<String> addresses;
  final String name;
  final List<int> _data;
  final void Function()? onSent;
  final void Function()? onExpired;
  final Set<Socket> _connections = {};
  late final Timer _expiry;
  bool _closed = false;
  int get port => _server.port;
  void _answerDiscovery(RawSocketEvent event) {
    if (_closed || event != RawSocketEvent.read) return;
    final packet = _discovery.receive();
    if (packet == null ||
        !_localAddress(packet.address) ||
        packet.data.length > 256) {
      return;
    }
    try {
      final query = utf8.decode(packet.data);
      if (!query.startsWith('$_protocol:discover:')) return;
      final nonce = query.substring('$_protocol:discover:'.length);
      if (nonce.length != 24) return;
      _discovery.send(
        utf8.encode(
          jsonEncode({
            'protocol': _protocol,
            'nonce': nonce,
            'name': name,
            'port': port,
          }),
        ),
        packet.address,
        packet.port,
      );
    } catch (_) {
      /* 忽略不合法发现报文。 */
    }
  }

  void _accept(Socket socket) {
    if (_closed ||
        !_localAddress(socket.remoteAddress) ||
        _connections.length >= 3) {
      socket.destroy();
      return;
    }
    _connections.add(socket);
    unawaited(_send(socket));
  }

  Future<void> _send(Socket socket) async {
    final channel = _Channel(socket);
    try {
      final request = await channel
          .readFrame(limit: 1024)
          .timeout(const Duration(seconds: 8));
      final pair = _newKeyPair();
      final publicKey = pair.publicKey.Q!.getEncoded();
      final key = _deriveKey(pair.privateKey, request, request, publicKey);
      await channel.send(publicKey).timeout(_transferTimeout);
      final packet = await channel
          .readFrame(limit: 1024)
          .timeout(const Duration(seconds: 8));
      final challenge = _open(packet, key, 'request');
      if (challenge.length != 32) throw const FormatException();
      // 绑定本次请求，旧响应不能被重放成一次新同步。
      final response = _seal([...challenge, ..._data], key, 'snapshot');
      await channel.send(response).timeout(_transferTimeout);
      if (!_closed) onSent?.call();
    } catch (_) {
      // 无效密钥或中断只关闭该连接，不输出密钥及数据内容。
    } finally {
      _connections.remove(socket);
      await channel.close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _expiry.cancel();
    _discovery.close();
    for (final socket in _connections.toList()) {
      socket.destroy();
    }
    await _server.close();
  }
}

class LanSyncTransport {
  Socket? _receiving;
  RawDatagramSocket? _discovering;
  bool _disposed = false;

  Future<LanSyncShare> share(
    LanSyncSnapshot snapshot, {
    void Function()? onSent,
    void Function()? onExpired,
    Duration lifetime = const Duration(minutes: 10),
    InternetAddress? bindAddress,
    String? deviceName,
  }) async {
    final data = snapshot.encode();
    LanSyncSnapshot.decode(data);
    final addresses = bindAddress == null
        ? (await NetworkInterface.list(type: InternetAddressType.IPv4))
              .expand((interface) => interface.addresses)
              .where((address) => _localAddress(address) && !address.isLoopback)
              .map((address) => address.address)
              .toSet()
              .toList()
        : [bindAddress.address];
    if (addresses.isEmpty) {
      throw const LanSyncException('未找到局域网地址，请先连接 Wi-Fi、网线或手机热点');
    }
    final server = await ServerSocket.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      0,
    );
    final RawDatagramSocket discovery;
    try {
      discovery = await RawDatagramSocket.bind(
        bindAddress ?? InternetAddress.anyIPv4,
        _discoveryPort,
        reuseAddress: false,
      );
    } catch (_) {
      await server.close();
      throw const LanSyncException('无法开启设备发现，请关闭其他正在发送的校园助手');
    }
    if (_disposed) {
      discovery.close();
      await server.close();
      throw const LanSyncException('同步页面已关闭');
    }
    final hostname = Platform.localHostname.trim();
    final rawName =
        (deviceName ??
                '${Platform.isAndroid
                    ? 'Android'
                    : Platform.isWindows
                    ? 'Windows'
                    : '设备'} · $hostname')
            .trim();
    final name = rawName.isEmpty
        ? '校园助手设备'
        : rawName.length > 128
        ? rawName.substring(0, 128)
        : rawName;
    return LanSyncShare._(
      server,
      discovery,
      addresses,
      name,
      data,
      onSent: onSent,
      onExpired: onExpired,
      lifetime: lifetime,
    );
  }

  Future<List<LanSyncDevice>> discover({
    Duration timeout = const Duration(seconds: 3),
    InternetAddress? target,
  }) async {
    if (_disposed) throw const LanSyncException('同步页面已关闭');
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    if (_disposed) {
      socket.close();
      return [];
    }
    _discovering?.close();
    _discovering = socket;
    socket.broadcastEnabled = true;
    final nonce = base64Url.encode(_randomBytes(18));
    final request = utf8.encode('$_protocol:discover:$nonce');
    final devices = <String, LanSyncDevice>{};
    final done = Completer<void>();
    final destination = target ?? InternetAddress('255.255.255.255');
    final subscription = socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        final packet = socket.receive();
        if (packet == null ||
            !_localAddress(packet.address) ||
            packet.data.length > 2048) {
          return;
        }
        try {
          final json =
              jsonDecode(utf8.decode(packet.data)) as Map<String, dynamic>;
          if (json['protocol'] != _protocol || json['nonce'] != nonce) return;
          final port = json['port'] as int;
          final name = json['name'] as String;
          if (port < 1 || port > 65535 || name.isEmpty || name.length > 128) {
            return;
          }
          final host = packet.address.address;
          devices['$host:$port'] = LanSyncDevice(
            name: name,
            host: host,
            port: port,
          );
        } catch (_) {
          /* 忽略无效回应。 */
        }
      },
      onError: (Object error) {
        if (!done.isCompleted) done.completeError(error);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    void probe() {
      if (_discovering != socket || done.isCompleted) return;
      try {
        socket.send(request, destination, _discoveryPort);
      } catch (error) {
        if (!done.isCompleted) done.completeError(error);
      }
    }

    final retry = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => probe(),
    );
    final expiry = Timer(timeout, () {
      if (!done.isCompleted) done.complete();
    });
    try {
      probe();
      await done.future;
      return devices.values.toList();
    } finally {
      retry.cancel();
      expiry.cancel();
      await subscription.cancel();
      socket.close();
      if (_discovering == socket) _discovering = null;
    }
  }

  Future<LanSyncSnapshot> receive(LanSyncDevice device) async {
    final address = InternetAddress.tryParse(device.host);
    if (address == null ||
        !_localAddress(address) ||
        device.port < 1 ||
        device.port > 65535) {
      throw const LanSyncException('设备地址无效');
    }
    _Channel? channel;
    try {
      final socket = await Socket.connect(
        address,
        device.port,
        timeout: const Duration(seconds: 8),
      );
      if (_disposed) {
        socket.destroy();
        throw const LanSyncException('同步页面已关闭');
      }
      _receiving = socket;
      channel = _Channel(socket);
      final pair = _newKeyPair();
      final publicKey = pair.publicKey.Q!.getEncoded();
      await channel.send(publicKey).timeout(_transferTimeout);
      final peer = await channel
          .readFrame(limit: 1024)
          .timeout(_transferTimeout);
      final key = _deriveKey(pair.privateKey, peer, publicKey, peer);
      final challenge = _randomBytes(32);
      await channel
          .send(_seal(challenge, key, 'request'))
          .timeout(_transferTimeout);
      final packet = await channel.readFrame().timeout(_transferTimeout);
      final data = _open(packet, key, 'snapshot');
      if (data.length < challenge.length) throw const FormatException();
      for (var i = 0; i < challenge.length; i++) {
        if (challenge[i] != data[i]) throw const FormatException();
      }
      return LanSyncSnapshot.decode(data.sublist(challenge.length));
    } on LanSyncException {
      rethrow;
    } on TimeoutException {
      throw const LanSyncException('连接超时，请保持两端同步页面打开，并检查防火墙及校园网设备隔离');
    } on SocketException {
      throw const LanSyncException('无法连接发送端，请确认同一局域网、发送仍开启且防火墙允许连接');
    } catch (_) {
      throw const LanSyncException('传输未完成或校验失败，未修改本机数据');
    } finally {
      _receiving = null;
      await channel?.close();
    }
  }

  void cancelReceive() => _receiving?.destroy();
  void dispose() {
    _disposed = true;
    _discovering?.close();
    _discovering = null;
    cancelReceive();
  }
}
