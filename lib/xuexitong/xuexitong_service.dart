import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_chaoxing/flutter_chaoxing.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'xuexitong_course_cache.dart';
import 'xuexitong_due_time.dart';
import 'xuexitong_practice_answer.dart';
import 'xuexitong_session_store.dart';
import 'xuexitong_task_status.dart';

/// 学习通集成中面向上层的失败类型。
enum XuexitongFailureKind {
  loginRequired,
  badCredentials,
  captcha,
  secondaryVerification,
  passwordReset,
  network,
  api,
  unknown,
}

/// 带用户可读信息和验证链接的学习通异常。
class XuexitongException implements Exception {
  const XuexitongException(
    this.message, {
    this.kind = XuexitongFailureKind.unknown,
    this.verificationUrl,
  });

  final String message;
  final XuexitongFailureKind kind;

  /// 验证码或新设备验证页面；只有部分失败类型会提供。
  final String? verificationUrl;

  bool get needsHumanVerification =>
      kind == XuexitongFailureKind.captcha ||
      kind == XuexitongFailureKind.secondaryVerification ||
      kind == XuexitongFailureKind.passwordReset;

  @override
  String toString() => message;
}

/// 一次任务拉取的结果。
class XuexitongSyncResult {
  const XuexitongSyncResult({
    required this.tasks,
    this.warnings = const [],
    this.usedFallback = false,
    this.diagnostics = const [],
    this.reconciledCourseNames = const <String>{},
  });

  final List<ChaoxingTaskItem> tasks;
  final List<String> warnings;

  /// 原生任务列表不可用时，是否改用了课程作业/考试页。
  final bool usedFallback;

  /// 给用户看的诊断信息：课程数、活动名称/类型/状态等。
  final List<String> diagnostics;

  /// 本次成功拉到活动列表的课程名。合并时以这些课程的结果为准，
  /// 清理平台上已不再返回的旧随堂练习。
  final Set<String> reconciledCourseNames;

  int get workCount => tasks.where((task) => task.type != 'exam').length;

  int get examCount => tasks.where((task) => task.type == 'exam').length;
}

/// 学习通登录与只读数据同步。
///
/// 登录态优先复用；Cookie 失效时用保存的账号密码静默重登一次。拉取失败不会
/// 向学习通写入任何数据。
class XuexitongService {
  XuexitongService({
    XuexitongSessionStore? store,
    ChaoxingAuthService? auth,
    ChaoxingApiService? api,
    XuexitongCourseCache? courseCache,
    Dio? dio,
    ChaoxingLogger? logger,
    this.autoLoginCooldown = const Duration(seconds: 30),
  }) : _store = store ?? XuexitongSessionStore(),
       _auth = auth ?? ChaoxingAuthService(logger: logger),
       _api = api ?? ChaoxingApiService(),
       _courseCache = courseCache ?? XuexitongCourseCache(),
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 15),
               receiveTimeout: const Duration(seconds: 20),
               followRedirects: false,
               validateStatus: (status) => status != null && status < 500,
             ),
           );

  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 9 Pro) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  static const String _courseListUrl =
      'https://mooc1-api.chaoxing.com/mycourse/backclazzdata';
  static const String _deviceIdStorageKey = 'xuexitong_device_id_v1';
  // v1 未区分请求失败和无截止时间，不复用旧缓存。
  static const String _taskDetailCacheKey = 'xuexitong_task_detail_cache_v2';
  static const Duration _taskDetailRefreshInterval = Duration(minutes: 15);

  final XuexitongSessionStore _store;
  final ChaoxingAuthService _auth;
  final ChaoxingApiService _api;
  final XuexitongCourseCache _courseCache;
  final Dio _dio;
  final Duration autoLoginCooldown;

  DateTime? _lastAutoLoginFailureAt;
  String? _officialUserAgentCache;
  List<_FallbackCourse>? _courseListCache;
  DateTime? _courseListCacheAt;

  Future<XuexitongStoredState> loadStoredState() => _store.load();

  /// 账号密码登录。成功后才保存凭据和会话。
  Future<XuexitongStoredState> login({
    required String account,
    required String password,
  }) async {
    final cleanAccount = account.trim();
    if (cleanAccount.isEmpty || password.isEmpty) {
      throw const XuexitongException(
        '请填写学习通账号和密码。',
        kind: XuexitongFailureKind.badCredentials,
      );
    }

    final session = await _performLogin(cleanAccount, password);
    await _store.saveCredentials(account: cleanAccount, password: password);
    await _store.saveSession(session);
    _lastAutoLoginFailureAt = null;
    _courseListCache = null;
    _courseListCacheAt = null;
    return _store.load();
  }

  /// 清除账号、密码、登录态和同步时间。
  Future<void> logout() async {
    await _store.clear();
    _courseListCache = null;
    _courseListCacheAt = null;
  }

  /// 返回可用会话；没有登录态时用保存的凭据静默登录。
  Future<ChaoxingSession> ensureSession() async {
    final state = await _store.load();
    final session = state.session;
    if (session != null && session.isValid) return session;
    return _loginWithStoredCredentials();
  }

  /// 拉取作业与考试。原生任务列表失败时回退到课程作业/考试页。
  Future<XuexitongSyncResult> fetchTasks() async {
    try {
      return await _fetchTasks();
    } on XuexitongException {
      rethrow;
    } on ChaoxingSessionExpired {
      throw const XuexitongException(
        '学习通登录态已失效，请重新登录。',
        kind: XuexitongFailureKind.loginRequired,
      );
    } on ChaoxingSignRejected catch (error) {
      throw XuexitongException(
        '学习通接口返回异常：${error.message}',
        kind: XuexitongFailureKind.api,
      );
    } on ChaoxingSignNetworkFailure catch (error) {
      throw XuexitongException(
        '网络请求失败：${error.message}',
        kind: XuexitongFailureKind.network,
      );
    } catch (error) {
      throw XuexitongException('学习通同步失败：$error');
    }
  }

  Future<XuexitongSyncResult> _fetchTasks() async {
    final totalWatch = Stopwatch()..start();
    final sessionWatch = Stopwatch()..start();
    var session = await ensureSession();
    sessionWatch.stop();
    final warnings = <String>[];
    final diagnostics = <String>[];
    var usedFallback = false;

    List<ChaoxingTaskItem>? workTasks;
    final workWatch = Stopwatch()..start();
    try {
      workTasks = await _fetchTaskFeed(session, warnings);
    } on ChaoxingSessionExpired {
      session = await _relogin();
      workTasks = await _fetchTaskFeed(session, warnings);
    } on _FeedUnavailable catch (error) {
      debugPrint('[XXT] taskmsg unavailable: ${error.message}');
      usedFallback = true;
      warnings.add('原生任务列表不可用（${error.message}），已改用课程页面。');
    } on ChaoxingSignRejected catch (error) {
      debugPrint('[XXT] taskmsg rejected: ${error.message}');
      usedFallback = true;
      warnings.add('原生任务列表返回异常（${error.message}），已改用课程页面。');
    }

    // 预热课程列表，让回退和随堂练习共用同一份，避免重复请求。
    try {
      await _fetchCourses(session);
    } catch (_) {}

    final practiceWatch = Stopwatch()..start();
    final practiceFuture = _fetchPracticeActivities(
      session,
      warnings,
      diagnostics,
    );
    // 总列表请求成功也可能缺少新发布的任务，始终检查课程列表补齐。
    final fallbackFuture = _fetchFallbackTasks(
      session,
      warnings,
      diagnostics,
    ).whenComplete(workWatch.stop);

    final practice = await practiceFuture;
    practiceWatch.stop();
    final courseTasks = await fallbackFuture;
    final resolvedWorkTasks = _mergeWorkTasks(
      workTasks ?? const [],
      courseTasks,
    );
    diagnostics.add(
      '任务总列表：${workTasks?.length ?? 0} 条，课程列表：${courseTasks.length} 条',
    );
    final tasks = [...resolvedWorkTasks, ...practice.tasks];
    diagnostics.add('作业/考试任务：${resolvedWorkTasks.length} 条');
    diagnostics.add(
      '耗时：登录态 ${sessionWatch.elapsedMilliseconds}ms，'
      '作业/考试 ${workWatch.elapsedMilliseconds}ms（回退=${usedFallback ? '是' : '否'}），'
      '随堂练习 ${practiceWatch.elapsedMilliseconds}ms，'
      '总计 ${totalWatch.elapsedMilliseconds}ms',
    );
    debugPrint(
      '[XXT] session=${sessionWatch.elapsedMilliseconds}ms '
      'work=${workWatch.elapsedMilliseconds}ms fallback=$usedFallback '
      'practice=${practiceWatch.elapsedMilliseconds}ms '
      'total=${totalWatch.elapsedMilliseconds}ms',
    );

    await _store.saveLastSync(DateTime.now());
    await _saveSyncReport(diagnostics, warnings);
    return XuexitongSyncResult(
      tasks: tasks,
      warnings: warnings,
      usedFallback: usedFallback,
      diagnostics: diagnostics,
      reconciledCourseNames: practice.reconciledCourseNames,
    );
  }

  List<ChaoxingTaskItem> _mergeWorkTasks(
    List<ChaoxingTaskItem> feed,
    List<ChaoxingTaskItem> courses,
  ) {
    final seen = <String>{};
    final result = <ChaoxingTaskItem>[];
    for (final task in [...feed, ...courses]) {
      final url = task.doTaskUrl.trim();
      final uri = Uri.tryParse(url);
      final params = uri?.queryParameters.map(
        (key, value) => MapEntry(key.toLowerCase(), value),
      );
      final ref = params?['taskrefid'];
      final course = params?['courseid'];
      final clazz = params?['classid'];
      final keys = <String>{
        if (task.id.trim().isNotEmpty) 'id:${task.id.trim()}',
        if (url.isNotEmpty) 'url:$url',
        if (ref != null && course != null && clazz != null)
          'task:${task.type}:$course:$clazz:$ref',
      };
      if (keys.any(seen.contains)) {
        seen.addAll(keys);
        continue;
      }
      seen.addAll(keys);
      result.add(task);
    }
    return result;
  }

  /// 把最近一次同步的诊断留档，方便重启后回看（也便于排查某门课为什么没导入）。
  Future<void> _saveSyncReport(
    List<String> diagnostics,
    List<String> warnings,
  ) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(
        'xuexitong_last_report_v1',
        jsonEncode({
          'at': DateTime.now().toIso8601String(),
          'diagnostics': diagnostics,
          'warnings': warnings,
        }),
      );
    } catch (_) {
      // 留档失败不影响同步本身。
    }
  }

  Future<ChaoxingSession> _relogin() async {
    final state = await _store.load();
    if (!state.hasCredentials) {
      throw const XuexitongException(
        '学习通登录已失效，请重新输入账号密码。',
        kind: XuexitongFailureKind.loginRequired,
      );
    }
    final session = await _loginWithStoredCredentials();
    await _store.saveSession(session);
    return session;
  }

  Future<ChaoxingSession> _loginWithStoredCredentials() async {
    final state = await _store.load();
    if (!state.hasCredentials) {
      throw const XuexitongException(
        '还没有登录学习通，请先输入账号密码。',
        kind: XuexitongFailureKind.loginRequired,
      );
    }

    final lastFailure = _lastAutoLoginFailureAt;
    if (lastFailure != null &&
        DateTime.now().difference(lastFailure) < autoLoginCooldown) {
      throw const XuexitongException(
        '刚刚自动登录失败，请稍后再试，或打开学习通页面查看验证要求。',
        kind: XuexitongFailureKind.captcha,
      );
    }

    try {
      final session = await _performLogin(state.account!, state.password!);
      _lastAutoLoginFailureAt = null;
      return session;
    } on XuexitongException {
      _lastAutoLoginFailureAt = DateTime.now();
      rethrow;
    }
  }

  Future<ChaoxingSession> _performLogin(String account, String password) async {
    try {
      var session = await _auth.login(
        ChaoxingCredentials(account: account, password: password),
      );

      try {
        final profile = await _api.fetchUser(session);
        final data = ChaoxingApiService.asMap(profile['data']);
        final name = (data['name'] ?? data['nick'] ?? '').toString().trim();
        if (name.isNotEmpty) session = session.copyWith(name: name);
      } catch (_) {
        // 昵称只是展示信息，拉取失败不影响登录。
      }

      return session;
    } on ChaoxingAuthFailure catch (error) {
      throw _mapAuthFailure(error);
    } catch (error) {
      throw XuexitongException(
        '学习通登录失败：$error',
        kind: XuexitongFailureKind.network,
      );
    }
  }

  XuexitongException _mapAuthFailure(ChaoxingAuthFailure error) {
    return switch (error) {
      ChaoxingBadCredentials() => const XuexitongException(
        '学习通账号或密码不正确。',
        kind: XuexitongFailureKind.badCredentials,
      ),
      ChaoxingCaptchaRequired(:final webUrl) => XuexitongException(
        '学习通要求完成安全验证。请在浏览器打开验证页完成后再重试。',
        kind: XuexitongFailureKind.captcha,
        verificationUrl: webUrl,
      ),
      ChaoxingSecondaryVerificationRequired(:final webUrl) =>
        XuexitongException(
          '学习通要求新设备短信验证。请在学习通官方 App 或浏览器完成验证后重试。',
          kind: XuexitongFailureKind.secondaryVerification,
          verificationUrl: webUrl,
        ),
      ChaoxingPasswordResetRequired() => const XuexitongException(
        '学习通要求先重置弱密码，请在学习通官方 App 完成重置后重试。',
        kind: XuexitongFailureKind.passwordReset,
      ),
      ChaoxingCaptchaSendFailure(:final message) => XuexitongException(
        '学习通短信验证码发送失败：$message',
        kind: XuexitongFailureKind.captcha,
      ),
      ChaoxingNetworkFailure(:final message) => XuexitongException(
        '网络请求失败：$message',
        kind: XuexitongFailureKind.network,
      ),
    };
  }

  Future<List<ChaoxingTaskItem>> _fetchTaskFeed(
    ChaoxingSession session,
    List<String> warnings,
  ) async {
    const pageSize = 50;
    const maxItems = 300;
    const fields =
        'id,userid,taskrefid,classid,courseid,taskcreatetime,taskopentime,'
        'taskendtime,status,type,coursename,coursecover,title,dotaskurl,'
        'clientexam,finishstandard';

    final tasks = <ChaoxingTaskItem>[];
    var offset = 0;

    while (tasks.length < maxItems) {
      final uri = Uri.parse('https://mooc1-api.chaoxing.com/gas/taskmsg')
          .replace(
            queryParameters: {
              'id': '',
              'userid': session.puid,
              'type': '',
              'limit': '$pageSize',
              'offset': '$offset',
              'order': 'time',
              'orderway': 'desc',
              'fields': fields,
              'view': 'json',
            },
          );

      final body = await _getJson(session, uri);
      if (body['result'] != 1) {
        final message = (body['msg'] ?? body['errorMsg'] ?? '').toString();
        debugPrint('[XXT] taskmsg result=${body['result']} msg=$message');
        throw _FeedUnavailable(
          'result=${body['result']}${message.isEmpty ? '' : ' $message'}',
        );
      }

      final list = body['data'];
      if (list is! List || list.any((item) => item is! Map)) {
        throw const _FeedUnavailable('任务列表结构异常');
      }
      for (final item in list) {
        if (item is Map) {
          tasks.add(ChaoxingTaskItem.fromJson(item.cast<String, dynamic>()));
        }
      }
      if (list.length < pageSize) break;
      if (tasks.length >= maxItems) {
        warnings.add('任务总列表已达 $maxItems 条上限，本次结果可能不完整。');
      }
      offset += pageSize;
    }

    return tasks;
  }

  Future<List<ChaoxingTaskItem>> _fetchFallbackTasks(
    ChaoxingSession session,
    List<String> warnings,
    List<String> diagnostics,
  ) async {
    final List<_FallbackCourse> courses;
    try {
      courses = await _fetchCourses(session);
    } catch (error) {
      warnings.add('读取课程列表失败，无法改用课程页面：$error');
      return const [];
    }
    if (courses.isEmpty) {
      warnings.add('未能获取学习通课程列表，无法改用课程页面。');
      return const [];
    }

    final fallbackWatch = Stopwatch()..start();
    final allCourses = <_FallbackCourse>[];
    final seen = <String>{};
    for (final course in courses) {
      final key = '${course.courseId}:${course.classId}';
      if (seen.add(key)) allCourses.add(course);
    }
    if (allCourses.isEmpty) return const [];

    const concurrency = 6;
    final results = <_FallbackCourseTasks>[];
    for (var start = 0; start < allCourses.length; start += concurrency) {
      final batch = allCourses.skip(start).take(concurrency).toList();
      results.addAll(
        await Future.wait(
          batch.map((course) => _fetchFallbackCourseTasks(session, course)),
        ),
      );
    }
    final listElapsed = fallbackWatch.elapsedMilliseconds;

    final tasks = <ChaoxingTaskItem>[];
    final pending = <({ChaoxingCourseTask task, String courseName})>[];
    final activeExamLabels = <String>[];

    for (final result in results) {
      warnings.addAll(result.warnings);
      for (final task in result.tasks) {
        final taskStatus = _courseTaskStatus(task);
        if (taskStatus == XuexitongTaskStatus.unknown) {
          warnings.add(
            '「${result.course.courseName} · ${task.title}」提交状态未知，暂不纳入日程。',
          );
        }
        final isExam = task.type == ChaoxingCourseTask.exam;
        final finishedExam = isExam && _isFinishedExam(task);
        if (isExam && !finishedExam) {
          activeExamLabels.add('${result.course.courseName}·${task.title}');
        }
        final mapped = _mapCourseTask(
          task,
          result.course.courseName,
          allowNoDue: taskStatus != XuexitongTaskStatus.pending,
        );
        if (mapped != null) {
          tasks.add(mapped);
          continue;
        }
        // 已完成/已过期的考试不再请求详情，也不提示缺时间。
        if (finishedExam) continue;
        if (task.url.trim().isEmpty) {
          warnings.add(
            '「${result.course.courseName} · ${task.title}」未识别到截止时间'
            '（列表可能只提供发布时间），已跳过',
          );
          continue;
        }
        pending.add((task: task, courseName: result.course.courseName));
      }
    }
    diagnostics.add(
      '未结束考试：${activeExamLabels.isEmpty ? '无' : activeExamLabels.take(30).join(' / ')}'
      '${activeExamLabels.length > 30 ? ' 等 ${activeExamLabels.length} 条' : ''}',
    );

    // 列表页常常只给发布时间；截止时间只在任务详情页的“作答时间/考试时间”里。
    // 详情按批并发，避免十条任务串行排队。
    // 列表页常常只有发布时间；需要读取详情才能区分真正的截止时间和无截止任务。
    // 保证课程较多时不会因为前 10 条恰好占满而漏掉后面的作业。
    final detailCache = await _loadTaskDetailCache();
    final nowForCache = DateTime.now();
    final cachedTasks = <({ChaoxingCourseTask task, String courseName})>[];
    final tasksToFetch = <({ChaoxingCourseTask task, String courseName})>[];
    for (final item in pending) {
      final cached = detailCache[item.task.url.trim()];
      // 「未开始」的考试每次同步都重读详情：时间可能在平台上调整，且缓存
      // 过期后必须能重新解析，不能依赖某次偶然成功的旧缓存。
      final fresh =
          item.task.type != ChaoxingCourseTask.exam &&
          cached != null &&
          cached.title == item.task.title &&
          cached.status == item.task.statusText &&
          nowForCache.difference(cached.fetchedAt) < _taskDetailRefreshInterval;
      if (fresh) {
        cachedTasks.add(item);
      } else {
        tasksToFetch.add(item);
      }
    }
    const maxDetailFetches = 100;
    const detailConcurrency = 4;
    final detailTasks = tasksToFetch.take(maxDetailFetches).toList();
    final dueByUrl = <String, _TaskDetailResult>{};
    final detailWatch = Stopwatch()..start();
    for (
      var start = 0;
      start < detailTasks.length;
      start += detailConcurrency
    ) {
      final batch = detailTasks.skip(start).take(detailConcurrency).toList();
      final dues = await Future.wait(
        batch.map(
          (item) => _fetchDetailDueTime(
            session,
            item.task.url,
            followRedirects: item.task.type == ChaoxingCourseTask.exam,
          ),
        ),
      );
      for (var index = 0; index < batch.length; index++) {
        dueByUrl[batch[index].task.url] = dues[index];
      }
    }
    detailWatch.stop();

    for (final item in detailTasks) {
      final detail = dueByUrl[item.task.url]!;
      final previous = detailCache[item.task.url.trim()];
      final usablePrevious = previous?.title == item.task.title
          ? previous
          : null;
      // 失败或未识别时间时沿用已知时间，不把失败刷新成无截止缓存。
      final dueAt = detail.noDue ? null : detail.due ?? usablePrevious?.dueAt;
      final startAt = detail.start ?? usablePrevious?.startAt;
      if (detail.due != null || detail.noDue) {
        detailCache[item.task.url.trim()] = _TaskDetailCacheEntry(
          title: item.task.title,
          status: item.task.statusText,
          dueAt: dueAt,
          startAt: startAt,
          fetchedAt: nowForCache,
        );
      } else {
        warnings.add(
          '「${item.courseName} · ${item.task.title}」'
          '${detail.loaded ? '详情未识别到截止时间' : '详情读取失败'}，'
          '${usablePrevious == null ? '下次同步重试' : '暂用上次时间，下次同步重试'}。',
        );
      }
      if (!detail.loaded && usablePrevious == null) continue;
      final mapped = _mapCourseTask(
        item.task,
        item.courseName,
        dueAt: dueAt,
        examStartAt: startAt,
        allowNoDue: true,
      );
      if (mapped != null) {
        tasks.add(mapped);
        continue;
      }
      warnings.add(
        '「${item.courseName} · ${item.task.title}」未识别到截止时间'
        '（列表和详情都没有给出），已跳过',
      );
    }

    for (final item in cachedTasks) {
      final cached = detailCache[item.task.url.trim()]!;
      final mapped = _mapCourseTask(
        item.task,
        item.courseName,
        dueAt: cached.dueAt,
        examStartAt: cached.startAt,
        allowNoDue: true,
      );
      if (mapped != null) tasks.add(mapped);
    }
    await _saveTaskDetailCache(detailCache);

    if (tasksToFetch.length > maxDetailFetches) {
      warnings.add(
        '详情请求已达上限（$maxDetailFetches 次），'
        '${tasksToFetch.length - maxDetailFetches} 条任务未尝试读取详情。',
      );
    }

    diagnostics.add(
      '作业/考试回退：${allCourses.length} 门课程，'
      '列表 $listElapsed ms，详情 ${detailTasks.length} 次/'
      '${detailWatch.elapsedMilliseconds}ms',
    );
    debugPrint(
      '[XXT] fallback courses=${allCourses.length} '
      'list=${listElapsed}ms detail=${detailWatch.elapsedMilliseconds}ms '
      'total=${fallbackWatch.elapsedMilliseconds}ms',
    );
    return tasks;
  }

  Future<Map<String, _TaskDetailCacheEntry>> _loadTaskDetailCache() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_taskDetailCacheKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map(
        (key, value) => MapEntry(
          key,
          _TaskDetailCacheEntry.fromJson(value as Map<String, dynamic>),
        ),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveTaskDetailCache(
    Map<String, _TaskDetailCacheEntry> cache,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _taskDetailCacheKey,
      jsonEncode(cache.map((key, value) => MapEntry(key, value.toJson()))),
    );
  }

  Future<_FallbackCourseTasks> _fetchFallbackCourseTasks(
    ChaoxingSession session,
    _FallbackCourse course,
  ) async {
    final tasks = <ChaoxingCourseTask>[];
    final warnings = <String>[];

    final workFuture = _api
        .fetchWorkList(
          session,
          courseId: course.courseId,
          classId: course.classId,
        )
        .catchError((Object error) {
          warnings.add('读取「${course.courseName}」作业失败：$error');
          return <ChaoxingCourseTask>[];
        });
    final examFuture = _api
        .fetchExamList(
          session,
          courseId: course.courseId,
          classId: course.classId,
        )
        .catchError((Object error) {
          warnings.add('读取「${course.courseName}」考试失败：$error');
          return <ChaoxingCourseTask>[];
        });

    final results = await Future.wait([workFuture, examFuture]);
    tasks.addAll(results[0]);
    tasks.addAll(results[1]);

    return _FallbackCourseTasks(
      course: course,
      tasks: tasks,
      warnings: warnings,
    );
  }

  Future<_TaskDetailResult> _fetchDetailDueTime(
    ChaoxingSession session,
    String rawUrl, {
    bool followRedirects = false,
  }) async {
    final resolved = _resolveTaskUrl(rawUrl);
    if (resolved == null) return const _TaskDetailResult();
    var uri = resolved;

    const maxHops = 2;
    Response<String>? response;
    for (var hop = 0; hop <= maxHops; hop++) {
      try {
        response = await _dio
            .get<String>(
              uri.toString(),
              options: Options(
                headers: {
                  ..._headers(session),
                  'Referer': 'https://mooc1.chaoxing.com/',
                },
                responseType: ResponseType.plain,
                followRedirects: false,
                // 考试详情会 302 到 /exam-ans；超时兜底，避免拖住整次同步。
                receiveTimeout: const Duration(seconds: 8),
                validateStatus: (status) => status != null && status < 500,
              ),
            )
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        return const _TaskDetailResult();
      }
      final status = response.statusCode ?? 0;
      final location = response.headers.value('location') ?? '';
      if (followRedirects &&
          status >= 300 &&
          status < 400 &&
          location.isNotEmpty &&
          hop < maxHops) {
        uri = uri.resolve(location);
        continue;
      }
      break;
    }

    if (response == null) return const _TaskDetailResult();
    final code = response.statusCode ?? 0;
    final html = response.data ?? '';
    if (code < 200 || code >= 300) return const _TaskDetailResult();

    if (html.contains('passport2.chaoxing.com/login') ||
        html.contains('<title>登录')) {
      return const _TaskDetailResult();
    }

    final text = html_parser.parse(html).body?.text ?? '';
    final due = parseXuexitongDueTime(text);
    return _TaskDetailResult(
      loaded: text.trim().isNotEmpty,
      noDue:
          due == null &&
          RegExp(
            r'无截止时间|不限时|不限制时间|永不过期|\b(no deadline|no time limit)\b',
            caseSensitive: false,
          ).hasMatch(text),
      due: due,
      start: parseXuexitongExamStartTime(text),
    );
  }

  Uri? _resolveTaskUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) return null;
    if (parsed.hasScheme) {
      // 包里的列表解析用 mooc1-api 作 base，详情页实际在 mooc1 上。
      if (parsed.host == 'mooc1-api.chaoxing.com') {
        return parsed.replace(host: 'mooc1.chaoxing.com');
      }
      return parsed;
    }
    return Uri.parse('https://mooc1.chaoxing.com').resolveUri(parsed);
  }

  Future<List<_FallbackCourse>> _fetchCourses(ChaoxingSession session) async {
    final cached = _courseListCache;
    final cachedAt = _courseListCacheAt;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(minutes: 10)) {
      return cached;
    }

    final uri = Uri.parse(_courseListUrl).replace(
      queryParameters: {'view': 'json', 'getTchClazzType': '1', 'mcode': ''},
    );
    final body = await _getJson(session, uri);
    if (body['result'] != 1) return const [];

    final channels = body['channelList'];
    if (channels is! List) return const [];

    final courses = <_FallbackCourse>[];
    for (final channel in channels) {
      final resource = ChaoxingApiService.asMap(channel);
      var content = resource['content'];
      if (content is String) {
        try {
          content = jsonDecode(content);
        } on FormatException {
          continue;
        }
      }
      final clazz = ChaoxingApiService.asMap(content);
      if (clazz.isEmpty) continue;

      final courseData = ChaoxingApiService.asMap(clazz['course'])['data'];
      if (courseData is List && courseData.isNotEmpty) {
        final classId = (clazz['id'] ?? resource['key'] ?? '').toString();
        if (classId.isEmpty) continue;
        for (final entry in courseData) {
          final course = ChaoxingApiService.asMap(entry);
          final courseId = (course['id'] ?? '').toString();
          if (courseId.isEmpty) continue;
          courses.add(
            _FallbackCourse(
              courseId: courseId,
              classId: classId,
              courseName: (course['name'] ?? '').toString(),
            ),
          );
        }
        continue;
      }

      final courseId = (clazz['id'] ?? '').toString();
      final clazzList = clazz['clazz'];
      if (courseId.isEmpty || clazzList is! List) continue;
      for (final entry in clazzList) {
        final clz = ChaoxingApiService.asMap(entry);
        final classId = (clz['id'] ?? '').toString();
        if (classId.isEmpty) continue;
        courses.add(
          _FallbackCourse(
            courseId: courseId,
            classId: classId,
            courseName: (clazz['name'] ?? '').toString(),
          ),
        );
      }
    }
    if (courses.isNotEmpty) {
      _courseListCache = courses;
      _courseListCacheAt = DateTime.now();
    }
    return courses;
  }

  /// 拉取“随堂练习”这类课堂活动。活动列表只有开始时间，结束时间要从
  /// `getPPTActiveInfo` 的 `endtime` 取；拿不到时按默认 1 小时估算。
  Future<_PracticeActivitiesResult> _fetchPracticeActivities(
    ChaoxingSession session,
    List<String> warnings,
    List<String> diagnostics,
  ) async {
    final coursesWatch = Stopwatch()..start();
    final List<_FallbackCourse> courses;
    try {
      courses = await _fetchCourses(session);
      coursesWatch.stop();
    } catch (error) {
      coursesWatch.stop();
      warnings.add('读取课程列表失败，未同步随堂练习：$error');
      return const _PracticeActivitiesResult(
        tasks: [],
        reconciledCourseNames: <String>{},
      );
    }
    if (courses.isEmpty) {
      diagnostics.add('课程列表：0 门');
      return const _PracticeActivitiesResult(
        tasks: [],
        reconciledCourseNames: <String>{},
      );
    }
    diagnostics.add('课程列表：${courses.length} 门');
    final reconciled = <String>{};

    final cache = await _loadCourseCache();
    final now = DateTime.now();
    final tasks = <ChaoxingTaskItem>[];
    final runningNames = <String>{};
    final seenCourses = <String>{};
    var infoRequests = 0;
    var infoNetMs = 0;
    var courseRequests = 0;
    var courseNetMs = 0;
    var limitWarningAdded = false;
    var answerChecks = 0;
    var answerFailures = 0;
    var answerNetMs = 0;
    var answerLimitWarningAdded = false;
    const maxInfoRequests = 50;
    const maxAnswerChecks = 20;

    final toCheck = <_FallbackCourse>[];
    for (final course in courses) {
      final courseKey = '${course.courseId}:${course.classId}';
      if (seenCourses.add(courseKey)) toCheck.add(course);
    }

    // 预热官方 UA，避免并发请求各自生成不同的设备 ID。
    await _officialUserAgent();

    // 活动列表按批并发预取；并发过高容易被风控，8 门一批比较稳。
    final bodies = <String, Map<String, dynamic>>{};
    final bodyErrors = <String, Object>{};
    const courseConcurrency = 8;
    for (var start = 0; start < toCheck.length; start += courseConcurrency) {
      final batch = toCheck.skip(start).take(courseConcurrency).toList();
      await Future.wait(
        batch.map((course) async {
          final courseKey = '${course.courseId}:${course.classId}';
          final courseWatch = Stopwatch()..start();
          try {
            bodies[courseKey] = await _getJson(
              session,
              Uri.parse(
                'https://mobilelearn.chaoxing.com/ppt/activeAPI/taskactivelist',
              ).replace(
                queryParameters: {
                  'courseId': course.courseId,
                  'classId': course.classId,
                  'uid': session.puid,
                },
              ),
              officialUserAgent: true,
            );
          } catch (error) {
            bodyErrors[courseKey] = error;
          } finally {
            courseWatch.stop();
            courseRequests++;
            courseNetMs += courseWatch.elapsedMilliseconds;
          }
        }),
      );
    }

    for (final course in toCheck) {
      final courseKey = '${course.courseId}:${course.classId}';
      final cached = cache[courseKey];
      final body = bodies[courseKey];
      if (body == null) {
        final error = bodyErrors[courseKey];
        warnings.add('读取「${course.courseName}」课堂活动失败：$error');
        diagnostics.add('${course.courseName}：活动请求失败');
        continue;
      }

      if (body['status'] == 1) reconciled.add(course.courseName);
      final list = body['status'] == 1 ? body['activeList'] : null;
      final summaries = <String>[];
      DateTime? latestActivity;

      if (list is List) {
        for (final item in list) {
          if (item is! Map) continue;
          final mission = ChaoxingMission.fromMap(item.cast<String, dynamic>());
          final start = _fromEpoch(mission.startTime);
          if (start != null &&
              (latestActivity == null || start.isAfter(latestActivity))) {
            latestActivity = start;
          }

          if (summaries.length < 6) {
            summaries.add(
              '${_diagnosticName(mission)}'
              '(type=${mission.activeType},status=${mission.status})',
            );
          }

          if (mission.id.isEmpty) {
            diagnostics.add(
              '跳过：${course.courseName} · ${_diagnosticName(mission)}（缺少活动 id）',
            );
            continue;
          }

          // 只收还没截止的活动：进行中（status=1）或已排到未来（status=0）。
          // 已结束的历史活动一律跳过，不管是不是当天的。
          final running = mission.status == 1;
          final upcoming =
              mission.status == 0 && start != null && start.isAfter(now);
          final practice = _isPracticeActivity(mission);
          if (!running && !upcoming) {
            if (practice) {
              diagnostics.add(
                '跳过：${course.courseName} · ${_diagnosticName(mission)}'
                '（status=${mission.status}，活动已结束或未开放'
                '${start == null ? '' : '，开始于 ${_shortMoment(start)}'}）',
              );
            }
            continue;
          }

          if (!practice) {
            if (running) {
              final rawName = mission.nameOne.trim().isNotEmpty
                  ? mission.nameOne.trim()
                  : mission.nameTwo.trim();
              runningNames.add(rawName.isEmpty ? '未命名活动' : rawName);
              diagnostics.add(
                '未匹配：${course.courseName} · ${_diagnosticName(mission)}'
                '（type=${mission.activeType}，不算随堂练习）',
              );
            }
            continue;
          }

          diagnostics.add(
            '匹配：${course.courseName} · ${_activityTitle(mission)}'
            '（activeType=${mission.activeType}, status=${mission.status}）',
          );

          DateTime? endTime;
          if (infoRequests >= maxInfoRequests) {
            if (!limitWarningAdded) {
              limitWarningAdded = true;
              warnings.add(
                '随堂练习详情请求已达上限（$maxInfoRequests 次），'
                '其余活动按估算结束时间导入。',
              );
            }
          } else {
            infoRequests++;
            final infoWatch = Stopwatch()..start();
            endTime = await _fetchActivityEndTime(
              session,
              mission.id,
              diagnostics,
            );
            infoWatch.stop();
            infoNetMs += infoWatch.elapsedMilliseconds;
          }

          final title = _activityTitle(mission);
          final DateTime due;
          if (endTime != null && endTime.isAfter(now)) {
            due = endTime;
          } else if (endTime != null) {
            diagnostics.add(
              '跳过已过期：${course.courseName} · $title'
              '（${endTime.toIso8601String()}）',
            );
            continue;
          } else {
            // 平台没给结束时间时，随堂练习通常是老师手动结束。按“活动开始当天 23:59”
            // 估算，既能留下当天仍在进行的练习，也不会把几天前的旧活动一直往后挪。
            if (start == null) {
              warnings.add('「${course.courseName} · $title」未获取到开始/结束时间，已跳过');
              continue;
            }
            final estimated = DateTime(
              start.year,
              start.month,
              start.day,
              23,
              59,
            );
            if (!estimated.isAfter(now)) {
              diagnostics.add(
                '跳过已过期：${course.courseName} · $title'
                '（无结束时间，开始于 ${_shortMoment(start)}，按当天 23:59 已过）',
              );
              continue;
            }
            due = estimated;
            diagnostics.add(
              '「${course.courseName} · $title」平台未给结束时间，'
              '按 ${_shortMoment(due)} 估算',
            );
          }

          var completed = false;
          if (running &&
              mission.activeType == 42 &&
              mission.url.trim().isNotEmpty) {
            if (answerChecks >= maxAnswerChecks) {
              if (!answerLimitWarningAdded) {
                answerLimitWarningAdded = true;
                warnings.add(
                  '随堂练习提交状态检查已达上限（$maxAnswerChecks 次），'
                  '其余按未完成导入。',
                );
              }
            } else {
              answerChecks++;
              final answerWatch = Stopwatch()..start();
              final answered = await _fetchPracticeAnswered(
                session,
                mission.url,
              );
              answerWatch.stop();
              answerNetMs += answerWatch.elapsedMilliseconds;
              if (answered == null) {
                answerFailures++;
                diagnostics.add('提交状态读取失败：${course.courseName} · $title');
              } else {
                completed = answered;
                diagnostics.add(
                  '提交状态：${course.courseName} · $title → '
                  '${answered ? '已提交' : '未提交'}',
                );
              }
            }
          }

          tasks.add(
            ChaoxingTaskItem(
              id: 'activity:${mission.id}',
              title: title,
              courseName: course.courseName,
              type: 'activity',
              status: completed ? 1 : 0,
              openTime: _fromEpoch(mission.startTime) ?? DateTime.now(),
              endTime: due,
              doTaskUrl: mission.url,
            ),
          );
        }
      }

      final errorText = (body['errorMsg'] ?? body['msg'] ?? '').toString();
      final statusNote = body['status'] == 1
          ? ''
          : '（接口 status=${body['status']}'
                '${errorText.isEmpty ? '' : ' $errorText'}）';
      diagnostics.add(
        '${course.courseName}（${course.courseId}/${course.classId}）：'
        '${list is List ? list.length : 0} 个活动$statusNote'
        '${summaries.isEmpty ? '' : ' · ${summaries.join(' / ')}'}',
      );

      cache[courseKey] = XuexitongCourseActivity(
        firstCheckedAt: cached?.firstCheckedAt ?? now,
        lastActivityAt: _later(cached?.lastActivityAt, latestActivity),
      );
    }

    await _saveCourseCache(cache);

    if (tasks.isEmpty && runningNames.isNotEmpty) {
      warnings.add(
        '未发现随堂练习；当前进行中的课堂活动：'
        '${runningNames.take(10).join('、')}',
      );
    }

    diagnostics.add(
      '耗时：课程列表 ${coursesWatch.elapsedMilliseconds}ms，'
      '课堂活动 $courseRequests 次/${courseNetMs}ms，'
      '活动详情 $infoRequests 次/${infoNetMs}ms，'
      '提交状态 $answerChecks 次/${answerNetMs}ms'
      '${answerFailures == 0 ? '' : '（失败 $answerFailures 次）'}',
    );
    debugPrint(
      '[XXT] courses=${coursesWatch.elapsedMilliseconds}ms '
      'courseReqs=$courseRequests courseNet=${courseNetMs}ms '
      'infoReqs=$infoRequests infoNet=${infoNetMs}ms '
      'answerReqs=$answerChecks answerNet=${answerNetMs}ms '
      'answerFail=$answerFailures',
    );
    diagnostics.add('随堂练习入库：${tasks.length} 条');
    return _PracticeActivitiesResult(
      tasks: tasks,
      reconciledCourseNames: reconciled,
    );
  }

  String _diagnosticName(ChaoxingMission mission) {
    final name = mission.nameOne.trim().isNotEmpty
        ? mission.nameOne.trim()
        : mission.nameTwo.trim().isNotEmpty
        ? mission.nameTwo.trim()
        : '未命名';
    return name.length > 16 ? '${name.substring(0, 16)}…' : name;
  }

  Future<Map<String, XuexitongCourseActivity>> _loadCourseCache() async {
    try {
      return await _courseCache.load();
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveCourseCache(
    Map<String, XuexitongCourseActivity> cache,
  ) async {
    try {
      await _courseCache.save(cache);
    } catch (_) {
      // 缓存失败不影响本次同步。
    }
  }

  DateTime? _later(DateTime? left, DateTime? right) {
    if (left == null) return right;
    if (right == null) return left;
    return left.isAfter(right) ? left : right;
  }

  /// 随堂练习页面会按学生渲染提交状态；只读取页面里的“已提交”标记，
  /// 读取失败时返回 null，不把失败当成未提交。
  Future<bool?> _fetchPracticeAnswered(
    ChaoxingSession session,
    String rawUrl,
  ) async {
    final uri = _resolveTaskUrl(rawUrl);
    if (uri == null) return null;

    try {
      final response = await _dio.get<String>(
        uri.toString(),
        options: Options(
          headers: _headers(session),
          responseType: ResponseType.plain,
          followRedirects: true,
          receiveTimeout: const Duration(seconds: 15),
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      final code = response.statusCode ?? 0;
      if (code < 200 || code >= 400) return null;
      final html = response.data ?? '';
      if (html.contains('passport2.chaoxing.com/login') ||
          html.contains('<title>登录')) {
        return null;
      }
      return parseXuexitongPracticeAnswered(html);
    } catch (_) {
      return null;
    }
  }

  Future<DateTime?> _fetchActivityEndTime(
    ChaoxingSession session,
    String activeId,
    List<String> diagnostics,
  ) async {
    final uri = Uri.parse(
      'https://mobilelearn.chaoxing.com/v2/apis/active/getPPTActiveInfo',
    ).replace(queryParameters: {'activeId': activeId});

    try {
      final body = await _getJson(session, uri, officialUserAgent: true);
      final info = ChaoxingActiveInfo.parse(body);
      if (info == null) {
        diagnostics.add('活动 $activeId 详情无数据（result=${body['result']}）');
        return null;
      }
      final endTime = info.endTime;
      if (endTime == null || endTime <= 0) {
        diagnostics.add('活动 $activeId 详情未返回 endtime');
        return null;
      }
      return _fromEpoch(endTime);
    } catch (error) {
      diagnostics.add('活动 $activeId 详情请求失败：$error');
    }
    return null;
  }

  String _shortMoment(DateTime moment) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(moment.month)}-${two(moment.day)} '
        '${two(moment.hour)}:${two(moment.minute)}';
  }

  DateTime? _fromEpoch(int value) {
    if (value <= 0) return null;
    // 兼容秒级和毫秒级时间戳。
    final millis = value < 100000000000 ? value * 1000 : value;
    return DateTime.fromMillisecondsSinceEpoch(millis);
  }

  bool _isPracticeActivity(ChaoxingMission mission) {
    // activeType 42 是随堂练习；标题可能是题目本身，不能只靠“练习”二字。
    if (mission.activeType == 42) return true;
    final text =
        '${mission.nameOne} ${mission.nameTwo} ${mission.nameFour} '
        '${mission.description}';
    return text.contains('随堂练习') ||
        text.contains('练习') ||
        mission.url.toLowerCase().contains('exercise');
  }

  String _activityTitle(ChaoxingMission mission) {
    final one = mission.nameOne.trim();
    if (one.isNotEmpty) return one;
    final two = mission.nameTwo.trim();
    return two.isNotEmpty ? two : '随堂练习';
  }

  ChaoxingTaskItem? _mapCourseTask(
    ChaoxingCourseTask task,
    String courseName, {
    DateTime? dueAt,
    DateTime? examStartAt,
    bool allowNoDue = false,
  }) {
    final text = task.type == ChaoxingCourseTask.exam
        ? '考试时间：${task.detail} ${task.statusText} ${task.title}'
        : '${task.detail} ${task.statusText} ${task.title}';
    final due = dueAt ?? parseXuexitongDueTime(text);
    if (due == null && task.url.trim().isNotEmpty && !allowNoDue) return null;

    final externalId = task.url.trim().isNotEmpty
        ? task.url.trim()
        : '$courseName:${task.type}:${task.title}';
    return ChaoxingTaskItem(
      id: externalId,
      title: task.title,
      courseName: courseName,
      type: task.type,
      // -1 仅用于本地同步管线：明确已结束但未证实提交，供映射层清理。
      status: switch (_courseTaskStatus(task)) {
        XuexitongTaskStatus.submitted => 1,
        XuexitongTaskStatus.closed => -1,
        XuexitongTaskStatus.unknown => -2,
        XuexitongTaskStatus.pending => 0,
      },
      openTime: task.type == ChaoxingCourseTask.exam
          ? (examStartAt ??
                parseXuexitongExamStartTime(text) ??
                DateTime.fromMillisecondsSinceEpoch(0))
          : DateTime.fromMillisecondsSinceEpoch(0),
      // ChaoxingTaskItem 使用纪元时间表示平台明确没有截止时间；
      // 后续映射层会把它转换为本地无截止日程。
      endTime: due ?? DateTime.fromMillisecondsSinceEpoch(0),
      doTaskUrl: task.url,
    );
  }

  /// 已提交或明确结束的考试不再读取详情；未知数字状态不作猜测。
  bool _isFinishedExam(ChaoxingCourseTask task) {
    final status = _courseTaskStatus(task);
    return status == XuexitongTaskStatus.submitted ||
        status == XuexitongTaskStatus.closed;
  }

  XuexitongTaskStatus _courseTaskStatus(ChaoxingCourseTask task) {
    final status = parseXuexitongTaskStatus(task.statusText);
    if (status != XuexitongTaskStatus.unknown) return status;
    // 部分列表把状态放在 span 等节点里，依赖包仅提取 b 标签。
    // 排除标题，避免“未完成练习”等任务名称影响状态判断。
    final detail = task.detail.replaceAll(task.title, '').trim();
    return parseXuexitongTaskStatus(detail);
  }

  Map<String, String> _headers(ChaoxingSession session) => {
    'User-Agent': _browserUserAgent,
    'Accept': '*/*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
    'Cookie': session.cookieHeader,
  };

  /// `mobilelearn` 的活动接口只接受官方客户端 UA；浏览器 UA 会得到
  /// `{"status":0,"errorMsg":"请用学习通客户端打开活动列表"}`。
  Future<String> _officialUserAgent() async {
    final cached = _officialUserAgentCache;
    if (cached != null) return cached;

    final preferences = await SharedPreferences.getInstance();
    var uniqueId = preferences.getString(_deviceIdStorageKey);
    if (uniqueId == null || uniqueId.isEmpty) {
      uniqueId = const Uuid().v4().replaceAll('-', '');
      await preferences.setString(_deviceIdStorageKey, uniqueId);
    }

    final userAgent = ChaoxingUserAgent.build(uniqueId: uniqueId);
    _officialUserAgentCache = userAgent;
    return userAgent;
  }

  Future<Map<String, dynamic>> _getJson(
    ChaoxingSession session,
    Uri uri, {
    bool officialUserAgent = false,
  }) async {
    final headers = officialUserAgent
        ? {..._headers(session), 'User-Agent': await _officialUserAgent()}
        : _headers(session);

    final Response<String> response;
    try {
      response = await _dio.get<String>(
        uri.toString(),
        options: Options(
          headers: headers,
          responseType: ResponseType.plain,
          followRedirects: false,
          validateStatus: (status) => status != null && status < 500,
        ),
      );
    } catch (error) {
      throw XuexitongException(
        '网络请求失败：$error',
        kind: XuexitongFailureKind.network,
      );
    }

    final code = response.statusCode ?? 0;
    if (code >= 300 && code < 400) {
      throw const ChaoxingSessionExpired('学习通接口重定向，登录态可能已失效');
    }

    final text = response.data ?? '';
    if (text.contains('passport2.chaoxing.com/login') ||
        text.contains('<title>登录')) {
      throw const ChaoxingSessionExpired('学习通返回登录页，登录态已失效');
    }

    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return decoded.cast<String, dynamic>();
      throw const ChaoxingSignRejected('学习通接口返回的不是 JSON 对象');
    } on FormatException {
      throw ChaoxingSignRejected(
        '学习通接口返回了非 JSON 内容：'
        '${text.substring(0, text.length.clamp(0, 120))}',
      );
    }
  }
}

class _PracticeActivitiesResult {
  const _PracticeActivitiesResult({
    required this.tasks,
    required this.reconciledCourseNames,
  });

  final List<ChaoxingTaskItem> tasks;
  final Set<String> reconciledCourseNames;
}

class _FallbackCourseTasks {
  const _FallbackCourseTasks({
    required this.course,
    required this.tasks,
    required this.warnings,
  });

  final _FallbackCourse course;
  final List<ChaoxingCourseTask> tasks;
  final List<String> warnings;
}

class _TaskDetailResult {
  const _TaskDetailResult({
    this.due,
    this.start,
    this.loaded = false,
    this.noDue = false,
  });

  final DateTime? due;
  final DateTime? start;
  final bool loaded;
  final bool noDue;
}

class _TaskDetailCacheEntry {
  const _TaskDetailCacheEntry({
    required this.title,
    required this.status,
    required this.dueAt,
    this.startAt,
    required this.fetchedAt,
  });

  final String title;
  final String status;
  final DateTime? dueAt;
  final DateTime? startAt;
  final DateTime fetchedAt;

  Map<String, dynamic> toJson() => {
    'title': title,
    'status': status,
    'dueAt': dueAt?.toIso8601String(),
    'startAt': startAt?.toIso8601String(),
    'fetchedAt': fetchedAt.toIso8601String(),
  };

  factory _TaskDetailCacheEntry.fromJson(Map<String, dynamic> json) {
    return _TaskDetailCacheEntry(
      title: (json['title'] ?? '').toString(),
      status: (json['status'] ?? '').toString(),
      dueAt: DateTime.tryParse((json['dueAt'] ?? '').toString()),
      startAt: DateTime.tryParse((json['startAt'] ?? '').toString()),
      fetchedAt:
          DateTime.tryParse((json['fetchedAt'] ?? '').toString()) ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

class _FallbackCourse {
  const _FallbackCourse({
    required this.courseId,
    required this.classId,
    required this.courseName,
  });

  final String courseId;
  final String classId;
  final String courseName;
}

class _FeedUnavailable implements Exception {
  const _FeedUnavailable(this.message);

  final String message;
}
