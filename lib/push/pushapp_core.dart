part of mehery_sender;

mixin PushappCoreMixin on PushappBase {
  static const _prefCustomerProfilePayloadHashKey =
      'mesend_customer_profile_payload_hash';
  static const _prefCustomerProfileSyncedAtMsKey =
      'mesend_customer_profile_synced_at_ms';
  static const Duration _customerProfileMinSyncInterval =
      Duration(hours: 6);
  static const Duration _appOpenDebounceDuration = Duration(seconds: 2);
  static const int _networkRetryMaxAttempts = 3;
  static const Duration _networkRetryBaseDelay = Duration(seconds: 2);

  bool _isCustomerProfileSyncInFlight = false;
  Timer? _pendingAppOpenTimer;
  bool _appOpenSentInSession = false;
  Map<String, dynamic>? _pendingEventReferrer;
  String? _lastReferrerKey;
  DateTime? _lastReferrerAt;
  static const Duration _referrerDedupeWindow = Duration(seconds: 3);
  static const _prefFcmTokenKey = 'mesend_fcm_token';

Future<void> track(Map<String, dynamic> event) async {
    if (!_ensureDeviceRegistered('track')) {
      return;
    }
    final url = Uri.parse('$serverUrl/pushapp/api/v1/notification/push/track');

    final tokenRaw = event['t'] ?? event['token'];
    final token = tokenRaw?.toString().trim();
    final eventName = event['event']?.toString().trim();
    final ctaId = event['ctaId'] ?? event['cta_id'];
    final buttonId = event['button_id'] ?? event['buttonId'];

    if (token == null || token.isEmpty || eventName == null || eventName.isEmpty) {
      sdkPrint('PushApp: skipped push track — missing token or event');
      return;
    }

    final identity = await _pushTrackIdentity();
    final body = meSendPushTrackRequestBody(
      token: token,
      event: eventName,
      ctaId: ctaId?.toString(),
      buttonId: buttonId?.toString(),
      userId: identity.userId,
      deviceId: identity.deviceId,
      pId: identity.pId,
    );
    await _publishTrackIdentityToNative(identity);
    sdkPrint(
      'TRACK_CLICK event=$eventName ctaId=${ctaId ?? ''} '
      'button_id=${buttonId ?? ''} '
      'user_id=${identity.userId} device_id=${identity.deviceId} '
      'contact_id=${body['contact_id'] ?? ''} p_id=${identity.pId} body=$body',
    );

    // Match Unity: push track always sends X-OS-Name (Rickbell / backend routing).
    final deviceHeaders = await getDeviceHeaders();
    final requestHeaders = <String, String>{
      'Content-Type': 'application/json',
      ...deviceHeaders,
    };
    await _meSendHttpPost(
      url,
      headers: requestHeaders,
      body: jsonEncode(body),
      label: 'push_track',
    );
  }


  void registerPlaceholderListener(String placeholderId, void Function(List<dynamic>,String,String) callback) {
    _placeholderListeners[placeholderId] = callback;
  }

  void unregisterPlaceholderListener(String placeholderId) {
    _placeholderListeners.remove(placeholderId);
    _placeholderTemplateStyles.remove(placeholderId);
  }

  void sendWidgetOpen(String placeholderId) {
    sendEvent('widget_open', {'placeholder_id': placeholderId});
  }

  void initPage(String page){
    sdkPrint("in sdk init page");
    sendEvent("page_open", {"page": page});
    Future.delayed(const Duration(seconds: 2), () {
      _pollForNotificationData(userId);
    });
  }

  /// Initializes the SDK and registers the device using tokens from the host app.
  ///
  /// Returns `true` when the device is registered (or was already registered).
  /// Returns `false` when tokens are missing, registration fails, or the platform
  /// is unsupported — [registrationState] emits [MeSendDeviceRegistrationStatus.failed]
  /// with a readable [MeSendDeviceRegistrationState.message].
  ///
  /// Does not throw unless [meherySenderStrictRegistrationMode] is enabled.
  ///
  /// - **Android:** provide [fcmToken]
  /// - **iOS:** provide [apnsToken]; [fcmToken] is optional but recommended
  Future<bool> initializeAndSendToken({
    String? fcmToken,
    String? apnsToken,
  }) async {
    sdkPrint('Started Load');

    setupMethodChannelHandler();
    unawaited(_publishPushTrackConfigToNative());
    await _loadDeviceRegistrationState();
    final prefs = await SharedPreferences.getInstance();
    userId = prefs.getString('user_id') ?? '';
    await _hydratePIdFromStorage();

    try {
      if (Platform.isAndroid) {
        final token = fcmToken?.trim();
        if (token == null || token.isEmpty) {
          await _failDeviceRegistration('fcmToken is required on Android.');
          if (meherySenderStrictRegistrationMode) {
            throw ArgumentError('fcmToken is required on Android.');
          }
          return false;
        }

        if (!_deviceRegistered) {
          await prefs.setString('device_token', token);
          await _runWithRetry(
            () => sendTokenToServer('android', token),
            label: 'device_register',
          );
        } else {
          if (userId.isNotEmpty) {
            sdkPrint('User already logged in: $userId');
            _setupSocket(userId);
          }
          // Always refresh the server token. Cached registration used to skip
          // this when the local token was unchanged, leaving push_token null.
          await updateDeviceToken(token);
          await prefs.setString('device_token', token);
        }
      } else if (Platform.isIOS) {
        final apns = apnsToken?.trim();
        if (apns == null || apns.isEmpty) {
          await _failDeviceRegistration('apnsToken is required on iOS.');
          if (meherySenderStrictRegistrationMode) {
            throw ArgumentError('apnsToken is required on iOS.');
          }
          return false;
        }

        final fcm = fcmToken?.trim();

        if (!_deviceRegistered) {
          await prefs.setString('device_token', apns);
          if (fcm != null && fcm.isNotEmpty) {
            await prefs.setString(_prefFcmTokenKey, fcm);
          }
          await _runWithRetry(
            () => sendTokenToServer('ios', apns, fcmToken: fcm),
            label: 'device_register',
          );
        } else {
          if (userId.isNotEmpty) {
            sdkPrint('User already logged in: $userId');
            _setupSocket(userId);
          }
          await updateDeviceToken(apns, fcmToken: fcm);
          await prefs.setString('device_token', apns);
          if (fcm != null && fcm.isNotEmpty) {
            await prefs.setString(_prefFcmTokenKey, fcm);
          }
        }
      } else {
        sdkPrint('Unsupported platform.');
        await _failDeviceRegistration('Unsupported platform.');
        if (meherySenderStrictRegistrationMode) {
          throw UnsupportedError('Unsupported platform.');
        }
        return false;
      }

      if (_deviceRegistered) {
        _scheduleAppOpen();
        await _flushPendingNotificationTracks();
      }
      return _deviceRegistered;
    } catch (e) {
      sdkPrint('Error initializing push tokens: $e');
      await _failDeviceRegistration(e.toString());
      if (meherySenderStrictRegistrationMode) {
        rethrow;
      }
      return false;
    } finally {
      try {
        MeSendPushNotificationDisplay.attachFirebaseListeners();
      } catch (e) {
        sdkPrint('FCM listener attachment skipped: $e');
      }
    }
  }

  /// Logs the full FCM [RemoteMessage] data + notification payload to the console.
  static void logRemoteMessagePayload(RemoteMessage message, String source) {
    try {
      final payload = remoteMessageToDiagnosticsMap(message);
      final jsonStr = const JsonEncoder.withIndent('  ').convert(payload);
      meherySenderLog('payload:\n$jsonStr', tag: 'Push|$source');
    } catch (error, stackTrace) {
      meherySenderLog('failed to log payload: $error', tag: 'Push|$source');
      meherySenderLog('$stackTrace', tag: 'Push|$source');
    }
  }

  static Map<String, dynamic> remoteMessageToDiagnosticsMap(RemoteMessage message) {
    final Map<String, dynamic> out = {
      'messageId': message.messageId,
      'from': message.from,
      'sentTime': message.sentTime?.toIso8601String(),
      'ttl': message.ttl,
      'collapseKey': message.collapseKey,
      'data': message.data,
    };
    final RemoteNotification? n = message.notification;
    if (n != null) {
      out['notification'] = <String, dynamic>{
        'title': n.title,
        'body': n.body,
        if (n.android != null)
          'android': <String, dynamic>{
            'channelId': n.android!.channelId,
            'clickAction': n.android!.clickAction,
            'imageUrl': n.android!.imageUrl,
            'link': n.android!.link,
            'smallIcon': n.android!.smallIcon,
            'sound': n.android!.sound,
            'ticker': n.android!.ticker,
          },
        if (n.apple != null)
          'apple': <String, dynamic>{
            'badge': n.apple!.badge,
            'imageUrl': n.apple!.imageUrl,
            'subtitle': n.apple!.subtitle,
          },
      };
    }
    return out;
  }

  void setupMethodChannelHandler() {
    PushappBase._channel.setMethodCallHandler(_onNativeMethodCall);
  }

  Future<dynamic> _onNativeMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'ping':
        await ping();
        return null;
      case 'trackNotification':
        final args = meSendParseTrackNotificationArgs(call.arguments);
        if (args == null) {
          sdkPrint(
            'PushApp: ignored trackNotification — invalid arguments: '
            '${call.arguments}',
          );
          return null;
        }
        if (!meSendNotificationTrackHandledNatively(call.arguments)) {
          await trackNotificationEvent(
            args.token,
            args.event,
            ctaId: args.ctaId,
            buttonId: args.buttonId,
          );
        }
        handleNotificationPayload(call.arguments);
        return null;
      default:
        sdkPrint('PushApp: ignored unknown MethodChannel call: ${call.method}');
        return null;
    }
  }


  Future<void> trackNotificationEvent(
    String token,
    String event, {
    String? ctaId,
    String? buttonId,
  }) async {
    final normalizedToken = token.trim();
    final normalizedEvent = event.trim();
    if (normalizedToken.isEmpty || normalizedEvent.isEmpty) {
      sdkPrint('PushApp: skipped trackNotificationEvent — empty token or event');
      return;
    }
    if (!_ensureDeviceRegistered('trackNotificationEvent')) {
      _enqueuePendingNotificationTrack(
        token: normalizedToken,
        event: normalizedEvent,
        ctaId: ctaId,
        buttonId: buttonId,
      );
      return;
    }
    final url = Uri.parse('$serverUrl/pushapp/api/v1/notification/push/track');

    final identity = await _pushTrackIdentity();
    final body = meSendPushTrackRequestBody(
      token: normalizedToken,
      event: normalizedEvent,
      ctaId: ctaId,
      buttonId: buttonId,
      userId: identity.userId,
      deviceId: identity.deviceId,
      pId: identity.pId,
    );
    await _publishTrackIdentityToNative(identity);
    final contactId = (identity.userId.isNotEmpty && identity.deviceId.isNotEmpty)
        ? '${identity.userId}_${identity.deviceId}'
        : '';
    sdkPrint(
      'TRACK_CLICK event=$normalizedEvent ctaId=${ctaId ?? ''} '
      'button_id=${buttonId ?? ''} '
      'user_id=${identity.userId} device_id=${identity.deviceId} '
      'contact_id=$contactId p_id=${identity.pId} body=$body',
    );

    // Match Unity: push track always sends X-OS-Name (Rickbell / backend routing).
    final deviceHeaders = await getDeviceHeaders();
    final requestHeaders = <String, String>{
      'Content-Type': 'application/json',
      ...deviceHeaders,
    };
    try {
      final response = await _meSendHttpPost(
        url,
        headers: requestHeaders,
        body: jsonEncode(body),
        label: 'push_track',
      );

      if (response.statusCode == 200) {
        sdkPrint('✅ Notification event "$event" tracked successfully.');
      } else {
        sdkPrint('❌ Failed to track event ($event): ${response.statusCode} ${response.body}');
      }
    } catch (e) {
      sdkPrint('❌ Error tracking notification event: $e');
    }
  }



  /// Sends the token (APNs or Firebase) to the server.
  Future<void> sendTokenToServer(String tokenType, String token, {String? fcmToken}) async {
    sdkPrint("sendTokenToServer");
    try {
      final url = '$serverUrl/pushapp/api/device/register';
      sdkPrint('Server URL : $url');

      var deviceId = await getDeviceId();
      final deviceHeaders = await getDeviceHeaders();
      sdkPrint("ServerDeviceID: $deviceId");

      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };

      sdkPrint(requestHeaders.toString());

      final requestBody = {
        'platform': tokenType, // 'firebase' or 'apns'
        'token': token,
        'device_id': deviceId,
        'channel_id': channelId,
      };
      if(fcmToken != null){
        requestBody["fcm_token"] = fcmToken;
      }

      sdkPrint("Request Body: $requestBody");

      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'device_register',
      );
      sdkPrint("Register ${response.statusCode}");

      if (response.statusCode == 200 || response.statusCode == 201) {
        final responseData = jsonDecode(response.body);
        sdkPrint(response.body);
        await _absorbGuestIdFromRegisterResponse(responseData);
        await _absorbPIdFromResponseData(responseData);
        sdkPrint("guest_id: $guestId");
        sdkPrint("Token sent successfully!");
        await _markDeviceRegistered();
        await _flushPendingNotificationTracks();
      } else {
        sdkPrint("Failed to send token: ${response.body}");
        throw Exception("Failed to send token: ${response.body}");
      }

    } catch (e) {
      await _failDeviceRegistration(e.toString());
      sdkPrint("Error sending token to server: $e");
      rethrow;
    }
  }


  Future<void> updateDeviceToken(String token,{String? fcmToken}) async {
    if (!_ensureDeviceRegistered('updateDeviceToken')) {
      return;
    }
    sdkPrint("🔄 updateDeviceToken() called");
    final url = '$serverUrl/pushapp/api/update/token';

    var deviceId = await getDeviceId();
    await _hydrateGuestIdFromStorage();
    final identity = userId.trim().isNotEmpty ? userId.trim() : guestId.trim();
    final contactId = "${identity}_$deviceId";

    try {
      final requestBody = {
        'contact_id': contactId,
        'token': token,
        'channel_id': channelId,
      };

      final normalizedFcm = fcmToken?.trim();
      if (normalizedFcm != null && normalizedFcm.isNotEmpty) {
        requestBody['fcm_token'] = normalizedFcm;
      }

      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(requestBody),
        label: 'update_token',
      );

      if (response.statusCode == 200) {
        sdkPrint("✅ Token updated successfully on server.");
        _emitTokenRefreshed();
      } else {
        sdkPrint("❌ Failed to update token: ${response.statusCode} - ${response.body}");
      }
    } catch (e) {
      sdkPrint("🔥 Error updating device token: $e");
    }
  }



  /// Acknowledges an in-app notification.
  Future<void> ackNotification(String contactId, String messageId) async {
    if (!_ensureDeviceRegistered('api')) {
      return;
    }
    try {
      final url = '$serverUrl/pushapp/api/v1/notification/in-app/ack';
      final requestHeaders = {
        'Content-Type': 'application/json',
      };
      final requestBody = {
        'contact_id': contactId,
        'messageId': messageId,
      };

      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'in_app_ack',
      );

      if (response.statusCode == 200) {
        sdkPrint("Notification acknowledged successfully!");
      } else {
        sdkPrint("Failed to acknowledge notification: ${response.body}");
        throw Exception("Failed to acknowledge notification: ${response.body}");
      }

    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      sdkPrint("Error acknowledging notification: $e");
      rethrow;
    }
  }



  /// Parses nested login / poll JSON for `session_id` / `sessionId` and saves it for [postSessionGeo].
  Future<void> absorbSessionFromApiJson(Map<String, dynamic> json) async {
    final sid = meSendExtractSessionIdFromDynamic(json);
    if (sid != null && sid.isNotEmpty) {
      await setPushSessionId(sid);
      sdkPrint('Push session id absorbed from API JSON');
    }
  }

  Future<void> _postDeviceLink({
    required String userId,
    required bool setupSocket,
  }) async {
    if (!_ensureDeviceRegistered('api')) {
      return;
    }
    try {
      var deviceId = await getDeviceId();
      final deviceHeaders = await getDeviceHeaders();
      sdkPrint('LoginDeviceID: $deviceId');

      final url = '$serverUrl/pushapp/api/device/link';
      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };
      sdkPrint(requestHeaders.toString());

      final requestBody = {
        'user_id': userId,
        'device_id': deviceId,
        'channel_id': channelId,
      };

      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'device_link',
      );
      sdkPrint('json ${jsonEncode(requestBody)}');
      sdkPrint('Response Status Code : ${response.statusCode}');
      sdkPrint('Response : ${response.body}');

      if (response.statusCode == 200 || response.statusCode == 201) {
        sdkPrint('User registered successfully!');
        final sid = meSendExtractSessionIdFromBody(response.body);
        if (sid != null && sid.isNotEmpty) {
          await setPushSessionId(sid);
          sdkPrint('Push session id saved for geo API');
        }
        await _absorbPIdFromResponseBody(response.body);
        if (setupSocket) {
          _setupSocket(userId);
        }
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('user_id', userId);
        await _publishTrackIdentityToNative(await _pushTrackIdentity());
      } else {
        sdkPrint('Failed to register user: ${response.body}');
        throw Exception('Failed to register user: ${response.body}');
      }

    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      sdkPrint('Error registering user: $e');

      rethrow;
    }
  }

  /// Clears locally stored session state for [userId] after delink or account switch.
  Future<void> _clearLocalUserSession(String userId) async {
    if (userId.isEmpty) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('user_id') ?? '';
    if (stored == userId) {
      await prefs.remove('user_id');
      await _clearSessionIdPrefs(prefs);
    }
    if (stored == userId || this.userId == userId) {
      await _clearPId();
    }
    if (this.userId == userId) {
      this.userId = '';
    }
  }

  /// Delinks [userId] from this device. Used by [logout] and account switch in [login].
  Future<void> _delinkUserFromDevice(
    String userId, {
    bool throwOnFailure = false,
    bool restoreGuestRegistration = false,
  }) async {
    if (userId.isEmpty) {
      return;
    }

    _socketService.disconnect();

    if (!_deviceRegistered) {
      await _clearLocalUserSession(userId);
      return;
    }

    try {
      final deviceId = await getDeviceId();
      final deviceHeaders = await getDeviceHeaders();
      final sessionId = await getPushSessionId();
      final url = '$serverUrl/pushapp/device/delink';
      final requestBody = <String, dynamic>{
        'user_id': userId,
        'device_id': deviceId,
      };
      if (sessionId != null && sessionId.isNotEmpty) {
        requestBody['session_id'] = sessionId;
      }
      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          ...deviceHeaders,
        },
        body: jsonEncode(requestBody),
        label: 'device_delink',
      );

      if (response.statusCode == 200) {
        sdkPrint('User delinked: $userId');
        await _clearLocalUserSession(userId);
      } else if (throwOnFailure) {
        throw Exception('Failed to log out user: ${response.body}');
      } else {
        sdkPrint(
          'Delink failed (continuing): ${response.statusCode} ${response.body}',
        );
        await _clearLocalUserSession(userId);
      }
    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      if (throwOnFailure) {
        sdkPrint('Error logging out user: $e');
        rethrow;
      }
      sdkPrint('Delink error (continuing): $e');
      await _clearLocalUserSession(userId);
    }

    if (restoreGuestRegistration) {
      await _attemptGuestReRegistration();
    }
  }

  /// Sends the userId to the server to register user.
  ///
  /// If another user is already linked on this device, the SDK delinks them first
  /// (server `device/delink` + local session clear) before linking [userId].
  ///
  /// If this device already has the same [userId] in prefs (repeat sign-in), still POSTs
  /// `device/link` to refresh [session id] for geo — without attaching a second socket.
  Future<void> login(String userId) async {
    await _loadDeviceRegistrationState();
    final prefs = await SharedPreferences.getInstance();
    final oldUserId = prefs.getString('user_id') ?? '';

    if (oldUserId.isNotEmpty && oldUserId != userId) {
      sdkPrint('PushApp: switching user from $oldUserId to $userId');
      await _delinkUserFromDevice(oldUserId);
    }

    this.userId = userId;

    if (!_deviceRegistered) {
      _pendingLoginUserId = userId;
      sdkPrint(
        'PushApp: login($userId) queued until device registration completes',
      );
      return;
    }

    await _loginNow(userId);
  }

  Future<void> _loginNow(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    final refreshSameUser =
        userId.isNotEmpty && prefs.getString('user_id') == userId;
    if (refreshSameUser) {
      sdkPrint('Same user already linked — refreshing device/link for push session id');
    }

    try {
      await _runWithRetry(
        () => _postDeviceLink(
          userId: userId,
          setupSocket: !refreshSameUser,
        ),
        label: 'device_link',
      );
      await _clearPendingLoginUserId();
    } catch (e) {
      // Keep the new user locally when device/link fails so in-app poll still
      // uses a real contact id, and retry the link later.
      sdkPrint(
        'device/link failed after retries — keeping $userId for in-app poll: $e',
      );
      this.userId = userId;
      await prefs.setString('user_id', userId);
      await _persistPendingLoginUserId(userId);
      _setupSocket(userId);
    }
  }


  void setInAppNotification(BuildContext context) {
    final navigator = Navigator.maybeOf(context);
    final resolvedContext = navigator?.context ?? context;

    if (resolvedContext is Element && !resolvedContext.mounted) {
      sdkPrint('In-app context not mounted yet');
      return;
    }

    if (navigator == null) {
      sdkPrint(
        'In-app context has no Navigator ancestor; '
        'use MaterialApp.navigatorKey.currentContext',
      );
    } else {
      sdkPrint('In-app context set!');
    }

    buildContext = resolvedContext;
  }


  void _setupSocket(String userId) {
    sdkPrint("SocketStarted : $userId");
    _socketService.connect(
      userId,
      tenant,
      _hostTld,
      wsUrlOverride: _wsUrlOverride,
    );

    _socketService.notificationStream.listen((notification) {
      sdkPrint("Received notification: $notification");
      _pollForNotificationData(userId);
    });
  }


Future<void> ping() async {
    if (!_ensureDeviceRegistered('ping')) {
      return;
    }
    var deviceId = await getDeviceId();
    final contactId = "${userId}_$deviceId";

    // 3️⃣ Build URL
    final url = Uri.parse('$serverUrl/pushapp/api/ping');
    sdkPrint("Ping → $url");

    try {
      // 4️⃣ Device headers
      final deviceHeaders = await getDeviceHeaders();

      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };

      sdkPrint("Attached device headers: $deviceHeaders");

      // 5️⃣ Payload
      final body = {
        "channel_id": channelId,
        "contact_id": contactId,
      };

      final jsonBody = jsonEncode(body);
      sdkPrint("Sending Ping Request: $url");
      sdkPrint("Payload: $jsonBody");

      // 6️⃣ API call
      final response = await _meSendHttpPost(
        url,
        headers: requestHeaders,
        body: jsonBody,
        label: 'ping',
      );

      sdkPrint("Ping Response Status: ${response.statusCode}");
      sdkPrint("Headers: ${response.headers}");

      if (response.body.isNotEmpty) {
        sdkPrint("Raw Ping Response: ${response.body}");
      }

      try {
        final json = jsonDecode(response.body);
        sdkPrint("Parsed Ping JSON: $json");
      } catch (e) {
        sdkPrint("Ping response is not valid JSON");
      }
    } catch (e) {
      sdkPrint("Ping request failed: $e");
    }
  }


  Future<void> createOrUpdateCustomerProfile({
    required Map<String, dynamic> additionalInfo,
    required Map<String, dynamic> cohorts,
    required String code,
    required void Function(bool success) completion,
  }) async {
    if (!_ensureDeviceRegistered('api')) {
      completion(false);
      return;
    }

    if (_isCustomerProfileSyncInFlight) {
      sdkPrint('Customer profile sync skipped — request already in flight');
      completion(false);
      return;
    }

    final normalizedCode = code.trim();
    if (normalizedCode.isEmpty) {
      completion(false);
      return;
    }

    final resolvedPId = await _resolvedPId();
    final body = <String, dynamic>{
      'additionalInfo': additionalInfo,
      'cohorts': cohorts,
      'code': normalizedCode,
    };
    final fingerprintPayload = <String, dynamic>{
      'additionalInfo': _normalizeJsonValue(additionalInfo),
      'cohorts': _normalizeJsonValue(cohorts),
      'code': normalizedCode,
    };
    if (resolvedPId.isNotEmpty) {
      body['p_id'] = resolvedPId;
      fingerprintPayload['p_id'] = resolvedPId;
    }
    final payloadHash = _fingerprintFromJson(fingerprintPayload);
    final prefs = await SharedPreferences.getInstance();
    final lastHash = prefs.getString(_prefCustomerProfilePayloadHashKey) ?? '';
    final lastSyncedAtMs = prefs.getInt(_prefCustomerProfileSyncedAtMsKey) ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final isWithinCooldown = lastSyncedAtMs > 0 &&
        (nowMs - lastSyncedAtMs) < _customerProfileMinSyncInterval.inMilliseconds;

    if (lastHash == payloadHash && isWithinCooldown) {
      sdkPrint('Customer profile sync skipped — unchanged payload within cooldown');
      completion(true);
      return;
    }

    final url = Uri.parse(
      '$serverUrl/pushapp/api/v1/customer/profile?${Uri(queryParameters: {'code': normalizedCode}).query}',
    );
    sdkPrint('createOrUpdateCustomerProfile (PUT) → $url');

    _isCustomerProfileSyncInFlight = true;
    try {
      final deviceHeaders = await getDeviceHeaders();

      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };

      final jsonBody = jsonEncode(body);
      sdkPrint('Payload for customer profile (PUT):\n$jsonBody');

      final response = await _meSendHttpPut(
        url,
        headers: requestHeaders,
        body: jsonBody,
        label: 'customer_profile',
      );

      sdkPrint('Customer profile (PUT) → Status: ${response.statusCode}');

      if (response.statusCode >= 200 && response.statusCode < 300) {
        await prefs.setString(_prefCustomerProfilePayloadHashKey, payloadHash);
        await prefs.setInt(_prefCustomerProfileSyncedAtMsKey, nowMs);
        completion(true);
      } else {
        sdkPrint('Failed response: ${response.body}');
        completion(false);
      }
    } catch (e) {
      sdkPrint('Customer profile PUT request failed: $e');
      completion(false);
    } finally {
      _isCustomerProfileSyncInFlight = false;
    }
  }









  Future<void> sendEvent(String eventName, Map<String, dynamic> eventData) async {
    await _loadDeviceRegistrationState();
    if (!_deviceRegistered) {
      _pendingEvents.add((name: eventName, data: eventData));
      sdkPrint(
        'PushApp: sendEvent($eventName) queued until device registration completes',
      );
      return;
    }
    await _sendEventNow(eventName, eventData);
  }

  Future<bool> _sendEventNow(
    String eventName,
    Map<String, dynamic> eventData,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    var resolvedUserId = prefs.getString('user_id') ?? '';

    if (resolvedUserId.isEmpty) {
      await _hydrateGuestIdFromStorage();
      resolvedUserId = guestId;
    }

    if (resolvedUserId.isEmpty) {
      await _attemptGuestReRegistration();
      await _hydrateGuestIdFromStorage();
      resolvedUserId = guestId;
    }

    if (resolvedUserId.isEmpty) {
      sdkPrint('PushApp: skipped event $eventName — no user_id or guest_id');
      return false;
    }

    try {
      final deviceHeaders = await getDeviceHeaders();
      final url = '$serverUrl/pushapp/api/v1/event';
      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };
      sdkPrint(requestHeaders.toString());

      final resolvedPId = await _resolvedPId();
      final requestBody = meSendEventRequestBody(
        userId: resolvedUserId,
        channelId: channelId,
        eventName: eventName,
        eventData: eventData,
        pId: resolvedPId,
      );

      sdkPrint(jsonEncode(requestBody));

      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'event',
      );

      if (response.statusCode == 200) {
        sdkPrint("Event sent successfully!");
        _pollForNotificationData(this.userId);
        return true;
      }
      sdkPrint("Failed to send event: ${response.body}");
      return false;
    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      sdkPrint("Error sending event: $e");
      return false;
    }
  }



  /// Logs out the user and clears local session state for this device.
  Future<void> logout(String userId) async {
    if (!_ensureDeviceRegistered('logout')) {
      return;
    }
    await _delinkUserFromDevice(
      userId,
      restoreGuestRegistration: true,
    );
  }

  /// SharedPreferences key for API session id — matches JSON field `session_id`.
  /// Use this when reading session id outside the SDK (e.g. `prefs.getString(Pushapp.sessionIdPrefsKey)`).
  static const String sessionIdPrefsKey = 'session_id';

  /// Legacy key from earlier SDK builds; migrated on read.
  static const _prefLegacySessionIdKey = 'mesend_pushapp_session_id';

  static Future<void> _clearSessionIdPrefs(SharedPreferences prefs) async {
    await prefs.remove(sessionIdPrefsKey);
    await prefs.remove(_prefLegacySessionIdKey);
  }

  /// Persists `session_id` in SharedPreferences under [sessionIdPrefsKey].
  /// Used by [postSessionGeo]. Call when your app receives `session_id` / `sessionId` from login or session APIs.
  Future<void> setPushSessionId(String sessionId) async {
    final prefs = await SharedPreferences.getInstance();
    final t = sessionId.trim();
    if (t.isEmpty) {
      await _clearSessionIdPrefs(prefs);
    } else {
      await prefs.setString(sessionIdPrefsKey, t);
      await prefs.remove(_prefLegacySessionIdKey);
    }
  }

  /// Session id from SharedPreferences (`session_id` key), if any.
  Future<String?> getPushSessionId() async {
    final prefs = await SharedPreferences.getInstance();
    final primary = prefs.getString(sessionIdPrefsKey);
    if (primary != null && primary.trim().isNotEmpty) {
      return primary.trim();
    }
    final legacy = prefs.getString(_prefLegacySessionIdKey);
    if (legacy != null && legacy.trim().isNotEmpty) {
      await prefs.setString(sessionIdPrefsKey, legacy.trim());
      await prefs.remove(_prefLegacySessionIdKey);
      return legacy.trim();
    }
    return null;
  }

  /// POST `$serverUrl/pushapp/api/session/geo` with the saved session id and [geo] as the `geoIP` body field.
  ///
  /// Returns `true` when the request was sent and the server returned 2xx. Returns `false` if no session id is stored or the request failed.
  Future<bool> postSessionGeo(PushSessionGeoData geo) async {
    if (!_ensureDeviceRegistered('postSessionGeo')) {
      return false;
    }
    final sessionId = await getPushSessionId();
    final url = '$serverUrl/pushapp/api/session/geo';
    if (sessionId == null || sessionId.isEmpty) {
      sdkPrint('postSessionGeo: no push session id; ensure login completed so device/link can persist session_id');
      return false;
    }
    try {
      final deviceHeaders = await getDeviceHeaders();
      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };
      final requestBody = {
        'session_id': sessionId,
        'geoIP': geo.toGeoIpJson(),
      };
      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'session_geo',
      );
      final ok = response.statusCode >= 200 && response.statusCode < 300;
      return ok;
    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      sdkPrint('postSessionGeo error: $e');
      return false;
    }
  }

  Future<({String userId, String deviceId, String pId})> _pushTrackIdentity() async {
    final prefs = await SharedPreferences.getInstance();
    var userId = (prefs.getString('user_id') ?? '').trim();
    if (userId.isEmpty) {
      await _hydrateGuestIdFromStorage();
      userId = guestId.trim();
    }
    final deviceId = await getDeviceId();
    final pId = await _resolvedPId();
    return (userId: userId, deviceId: deviceId, pId: pId);
  }

  Future<void> _publishPushTrackConfigToNative() async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      final identity = await _pushTrackIdentity();
      await PushappBase._channel.invokeMethod<void>('setPushTrackConfig', {
        'trackApiUrl': '$serverUrl/pushapp/api/v1/notification/push/track',
        if (identity.userId.isNotEmpty) 'user_id': identity.userId,
        if (identity.deviceId.isNotEmpty) 'device_id': identity.deviceId,
        if (identity.pId.isNotEmpty) 'p_id': identity.pId,
        if (appId.trim().isNotEmpty) 'app_id': appId.trim(),
        if (appSecret.trim().isNotEmpty) 'app_secret': appSecret.trim(),
      });
    } catch (_) {}
  }

  Future<void> _publishTrackIdentityToNative(
    ({String userId, String deviceId, String pId}) identity,
  ) async {
    if (!Platform.isAndroid) {
      return;
    }
    await _publishPushTrackConfigToNative();
  }

  final List<
      ({
        String token,
        String event,
        String? ctaId,
        String? buttonId,
      })> _pendingNotificationTracks = [];

  void _enqueuePendingNotificationTrack({
    required String token,
    required String event,
    String? ctaId,
    String? buttonId,
  }) {
    _pendingNotificationTracks.add((
      token: token,
      event: event,
      ctaId: ctaId,
      buttonId: buttonId,
    ));
    sdkPrint(
      'PushApp: queued notification track ($event) until device registers '
      '(pending=${_pendingNotificationTracks.length})',
    );
  }

  Future<void> _flushPendingNotificationTracks() async {
    if (_pendingNotificationTracks.isEmpty) {
      return;
    }
    final pending =
        List<({String token, String event, String? ctaId, String? buttonId})>.from(
          _pendingNotificationTracks,
        );
    _pendingNotificationTracks.clear();
    for (final item in pending) {
      await trackNotificationEvent(
        item.token,
        item.event,
        ctaId: item.ctaId,
        buttonId: item.buttonId,
      );
    }
  }

  static const _key = "persistent_device_id";
  static String? _cachedDeviceId;

  static Future<String> getDeviceId() async {
    // If already loaded in memory
    if (_cachedDeviceId != null) return _cachedDeviceId!;

    final prefs = await SharedPreferences.getInstance();
    final storedId = prefs.getString(_key);

    if (storedId != null) {
      _cachedDeviceId = storedId;
      return _cachedDeviceId!;
    }

    // First time: generate new ID
    final id = await AppSetId().getIdentifier();
    final timestamp = DateTime.now().millisecondsSinceEpoch;

    _cachedDeviceId = "${id}_$timestamp";

    // Persist to storage
    await prefs.setString(_key, _cachedDeviceId!);

    return _cachedDeviceId!;
  }


  final TooltipSdk sdk = TooltipSdk();
  Widget registerWidget({
    required String placeholderId,
    required Widget child,
  }) {
    sendEvent("widget_open", {"compare": placeholderId});
    return sdk.registerWidget(placeholderId: placeholderId, child: child);
  }


  Future<Map<String, String>> getDeviceHeaders() async {
    final packageInfo = await PackageInfo.fromPlatform();
    final mediaData = PlatformDispatcher.instance.views.first.physicalSize;
    final orientation = mediaData.width > mediaData.height ? 'Landscape' : 'Portrait';

    final headers = <String, String>{
      'X-App-Version': packageInfo.version,
      'X-SDK-Version': kPushappSdkVersion,
      'sdk_framework': kPushappSdkFramework,
      'sdk_version': kPushappSdkVersion,
      'X-Screen-Resolution': '${mediaData.width.toInt()}x${mediaData.height.toInt()}',
      'X-Device-Orientation': orientation,
      'X-Bundle-ID': packageInfo.packageName,
      'X-Timezone': DateTime.now().timeZoneName,
      'X-Locale': Platform.localeName,
    };

    final normalizedAppId = appId.trim();
    if (normalizedAppId.isNotEmpty) {
      headers['X-App-Id'] = normalizedAppId;
    }
    final normalizedAppSecret = appSecret.trim();
    if (normalizedAppSecret.isNotEmpty) {
      headers['X-App-Key'] = normalizedAppSecret;
    }

    if (Platform.isAndroid) {
      final androidInfo = await PushappBase._deviceInfoPlugin.androidInfo;
      final deviceId = await getDeviceId();
      headers.addAll({
        'X-Device-Model': androidInfo.model,
        // Match Unity / Rickbell: request.headers["x-os-name"] == "Android"|"iOS"
        'X-OS-Name': 'Android',
        'X-OS-Version': androidInfo.version.release,
        'X-Manufacturer': androidInfo.manufacturer,
        'X-API-Level': androidInfo.version.sdkInt.toString(),
        'X-Boot-Time': androidInfo.bootloader,
        'X-Device-ID': deviceId,
        'X-CPU-ABI': androidInfo.supportedAbis.join(', '),
      });

    } else if (Platform.isIOS) {
      final deviceId = await getDeviceId();
      final iosInfo = await PushappBase._deviceInfoPlugin.iosInfo;
      headers.addAll({
        'X-Device-Model': iosInfo.model,
        // Match Unity / Rickbell: request.headers["x-os-name"] == "Android"|"iOS"
        'X-OS-Name': 'iOS',
        'X-OS-Version': iosInfo.systemVersion,
        'X-System-Name': iosInfo.systemName,
        'X-Device-ID': deviceId,
        'X-Device-Name': iosInfo.name,
      });
    }
    return headers;
  }

  /// Attributes `app_open` from a notification click.
  ///
  /// Campaign and message ids are taken from [link] or a link inside [payload]
  /// first, then from the payload fields. [sourceType] is used when neither
  /// sets one (`notification` by default).
  ///
  /// A click still sends `app_open` when the app is already in the foreground.
  void handleNotificationPayload(
    dynamic payload, {
    String sourceType = 'notification',
    String? link,
  }) {
    final map = meSendCoerceMap(payload);
    final trimmedLink = (link ?? '').trim();
    if (map == null && trimmedLink.isEmpty) {
      return;
    }
    final referrer = meSendResolveEventReferrer(
      channelId: channelId,
      link: trimmedLink.isEmpty ? null : trimmedLink,
      payload: map,
      sourceType: sourceType,
    );
    _scheduleAppOpen(eventReferrer: referrer, immediate: true);
    final resolvedFromMap = meSendResolveNotificationOpenUrl(map).trim();
    final openUrl = trimmedLink.isNotEmpty
        ? trimmedLink
        : (resolvedFromMap.isNotEmpty
            ? resolvedFromMap
            : (meSendFirstReferrerLink(map) ?? '').trim());
    if (openUrl.isNotEmpty) {
      unawaited(meSendOpenNotificationClickUrl(openUrl));
    }
  }

  /// Attributes `app_open` from any incoming deep link (push, WhatsApp, email,
  /// SMS, or another channel).
  ///
  /// Link query params win. Missing campaign or message ids fall back to
  /// [payload]. [sourceType] is used only when the link and payload omit it.
  void handleIncomingLink(
    String link, {
    Map<String, dynamic>? payload,
    String? sourceType,
  }) {
    final trimmedLink = link.trim();
    final map = payload == null || payload.isEmpty ? null : payload;
    if (trimmedLink.isEmpty && map == null) {
      return;
    }
    final referrer = meSendResolveEventReferrer(
      channelId: channelId,
      link: trimmedLink.isEmpty ? null : trimmedLink,
      payload: map,
      sourceType: sourceType,
    );
    _scheduleAppOpen(eventReferrer: referrer, immediate: true);
  }

  void _scheduleAppOpen({
    Map<String, dynamic>? eventReferrer,
    bool immediate = false,
  }) {
    if (eventReferrer != null) {
      final key = _referrerDedupeKey(eventReferrer);
      final now = DateTime.now();
      if (_lastReferrerKey == key &&
          _lastReferrerAt != null &&
          now.difference(_lastReferrerAt!) < _referrerDedupeWindow) {
        return;
      }
      _lastReferrerKey = key;
      _lastReferrerAt = now;
      _pendingEventReferrer = eventReferrer;
    }

    if (immediate) {
      _pendingAppOpenTimer?.cancel();
      _pendingAppOpenTimer = null;
      unawaited(_emitAppOpenEvent());
      return;
    }

    if (_appOpenSentInSession) {
      return;
    }

    _pendingAppOpenTimer?.cancel();
    _pendingAppOpenTimer = Timer(_appOpenDebounceDuration, () {
      unawaited(_emitAppOpenEvent());
    });
  }

  Future<void> _emitAppOpenEvent() async {
    _pendingAppOpenTimer?.cancel();
    _pendingAppOpenTimer = null;

    if (_appOpenSentInSession && _pendingEventReferrer == null) {
      return;
    }

    final referrer = _pendingEventReferrer ??
        meSendBuildEventReferrer(channelId: channelId);
    _pendingEventReferrer = null;

    _appOpenSentInSession = true;
    await sendEvent('app_open', {'event_referrer': referrer});
  }

  String _referrerDedupeKey(Map<String, dynamic> referrer) {
    return [
      referrer['sourceType'],
      referrer['campaignId'],
      referrer['messageId'],
      referrer['click_token'],
    ].join('|');
  }

  Future<void> absorbPIdFromApiJson(Map<String, dynamic> json) async {
    final profileId = meSendExtractPIdFromDynamic(json);
    if (profileId == null || profileId.isEmpty) {
      return;
    }
    await _persistPId(profileId);
    sdkPrint('Push profile id absorbed from API JSON');
  }

  Future<void> _absorbPIdFromResponseData(dynamic responseData) async {
    final map = meSendCoerceMap(responseData);
    if (map == null) {
      return;
    }
    await absorbPIdFromApiJson(map);
  }

  Future<void> _absorbPIdFromResponseBody(String body) async {
    try {
      await _absorbPIdFromResponseData(jsonDecode(body));
    } catch (_) {
      // Register and link responses are still valid without a profile id.
    }
  }

  Future<void> _runWithRetry(
    Future<void> Function() operation, {
    required String label,
  }) async {
    Object? lastError;
    for (var attempt = 1; attempt <= _networkRetryMaxAttempts; attempt++) {
      try {
        await operation();
        return;
      } catch (error) {
        lastError = error;
        final canRetry = attempt < _networkRetryMaxAttempts &&
            _shouldRetryOperationError(error);
        sdkPrint(
          '$label attempt $attempt failed${canRetry ? ' — retrying' : ''}: $error',
        );
        if (!canRetry) {
          rethrow;
        }
        await Future<void>.delayed(
          _networkRetryBaseDelay * attempt,
        );
      }
    }
    throw lastError ?? Exception('$label failed');
  }

  bool _shouldRetryOperationError(Object error) {
    final message = error.toString().toLowerCase();
    return message.contains('socket') ||
        message.contains('timeout') ||
        message.contains('connection') ||
        message.contains('failed host lookup') ||
        message.contains('503') ||
        message.contains('502') ||
        message.contains('504');
  }

  Future<void> _absorbGuestIdFromRegisterResponse(dynamic responseData) async {
    if (responseData is! Map) {
      return;
    }
    final device = meSendCoerceMap(responseData['device']);
    final guestUserId = meSendParseString(device?['user_id']);
    if (guestUserId.isNotEmpty) {
      await _persistGuestId(guestUserId);
    }
  }

  Future<void> _attemptGuestReRegistration() async {
    if (!_deviceRegistered) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('device_token')?.trim();
    if (token == null || token.isEmpty) {
      sdkPrint('Guest re-registration skipped — no stored device token');
      return;
    }

    sdkPrint('Attempting guest re-registration after delink/logout');
    try {
      if (Platform.isAndroid) {
        await _refreshGuestRegistration('android', token);
      } else if (Platform.isIOS) {
        await _refreshGuestRegistration('ios', token);
      }
    } catch (e) {
      sdkPrint('Guest re-registration failed: $e');
    }
  }

  Future<void> _refreshGuestRegistration(String tokenType, String token) async {
    final url = '$serverUrl/pushapp/api/device/register';
    final deviceId = await getDeviceId();
    final deviceHeaders = await getDeviceHeaders();
    final requestBody = <String, dynamic>{
      'platform': tokenType,
      'token': token,
      'device_id': deviceId,
      'channel_id': channelId,
    };

    final response = await _meSendHttpPost(
      Uri.parse(url),
      headers: {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      },
      body: jsonEncode(requestBody),
      label: 'guest_re_register',
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final responseData = jsonDecode(response.body);
      await _absorbGuestIdFromRegisterResponse(responseData);
      await _absorbPIdFromResponseData(responseData);
      sdkPrint('Guest re-registration succeeded: guest_id=$guestId');
    } else {
      throw Exception(
        'Guest re-registration failed: ${response.statusCode} ${response.body}',
      );
    }
  }

  Object? _normalizeJsonValue(Object? value) {
    if (value == null) {
      return null;
    }
    if (value is String || value is num || value is bool) {
      return value;
    }
    if (value is Map) {
      return value.map(
        (key, nested) => MapEntry(key.toString(), _normalizeJsonValue(nested)),
      );
    }
    if (value is List) {
      return value.map(_normalizeJsonValue).toList();
    }
    return value.toString();
  }

  String _fingerprintFromJson(Object? value) {
    return jsonEncode(_normalizeJsonValue(value));
  }
}
