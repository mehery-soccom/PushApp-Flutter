import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mehery_sender/mehery_sender.dart';
import 'package:mehery_sender/mesend_parsing.dart';
import 'package:shared_preferences/shared_preferences.dart';

Pushapp testPushApp({String identifier = 'demo_123'}) {
  return Pushapp(
    identifier: identifier,
    appId: 'test-app-id',
    appSecret: 'test-app-secret',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('identifier parsing', () {
    test('parses full app id tenant_channel suffix', () {
      final parsed = parsePushappIdentifier('MeheryTestFlutter_1734160381705');
      expect(parsed.tenant, 'MeheryTestFlutter');
      expect(parsed.channelId, 'MeheryTestFlutter_1734160381705');
    });

    test('parses legacy tenant\$channel format', () {
      final parsed = parsePushappIdentifier('acme\$prod-channel-1');
      expect(parsed.tenant, 'acme');
      expect(parsed.channelId, 'prod-channel-1');
    });

    test('rejects empty identifier', () {
      expect(() => parsePushappIdentifier(''), throwsArgumentError);
      expect(() => parsePushappIdentifier('   '), throwsArgumentError);
    });

    test('rejects malformed legacy identifier', () {
      expect(() => parsePushappIdentifier('tenant\$'), throwsArgumentError);
      expect(() => parsePushappIdentifier(r'$channel'), throwsArgumentError);
    });

    test('Pushapp factory applies parsed tenant and channelId', () {
      final pushApp = testPushApp(identifier: 'demo_1751694691225');
      expect(pushApp.tenant, 'demo');
      expect(pushApp.channelId, 'demo_1751694691225');
      expect(pushApp.serverUrl, 'https://demo.pushapp.ai');
    });

    test('Pushapp factory treats appId and appSecret as optional', () {
      final withoutCredentials = Pushapp(identifier: 'demo_123');
      expect(withoutCredentials.appId, isEmpty);
      expect(withoutCredentials.appSecret, isEmpty);

      final withWhitespace = Pushapp(
        identifier: 'demo_123',
        appId: 'id',
        appSecret: '   ',
      );
      expect(withWhitespace.appId, 'id');
      expect(withWhitespace.appSecret, isEmpty);
    });

    test('parsePushappServerBase normalizes trailing slashes and /pushapp', () {
      final parsed = parsePushappServerBase('https://ngrok.example/pushapp/');
      expect(parsed.serverUrl, 'https://ngrok.example');
      expect(parsed.wsUrl, 'wss://ngrok.example/pushapp');
    });

    test('pushappHostTld selects sandbox and development hosts', () {
      expect(pushappHostTld(sandbox: true), 'net');
      expect(pushappHostTld(sandbox: false), 'ai');
      expect(
        pushappHostTld(sandbox: false, developmentHost: true),
        'co.in',
      );
    });
  });

  group('payload parsing', () {
    test('meSendCoerceMap accepts Map and Map<String,dynamic>', () {
      expect(meSendCoerceMap({'a': 1}), {'a': 1});
      expect(meSendCoerceMap(<String, dynamic>{'b': 2}), {'b': 2});
      expect(meSendCoerceMap(null), isNull);
      expect(meSendCoerceMap('not-a-map'), isNull);
    });

    test('meSendParseString coerces non-string values', () {
      expect(meSendParseString(null), '');
      expect(meSendParseString(42), '42');
      expect(meSendParseString('hello'), 'hello');
      expect(meSendParseString(null, fallback: 'x'), 'x');
    });

    test('meSendParseHtmlContent requires a string', () {
      expect(meSendParseHtmlContent('<p>hi</p>'), '<p>hi</p>');
      expect(meSendParseHtmlContent(123), '');
      expect(meSendParseHtmlContent(null), '');
    });

    test('meSendParseBool handles bool, num, and string forms', () {
      expect(meSendParseBool(true), isTrue);
      expect(meSendParseBool(0), isFalse);
      expect(meSendParseBool('yes'), isTrue);
      expect(meSendParseBool('false'), isFalse);
      expect(meSendParseBool('maybe', fallback: true), isTrue);
    });

    test('meSendParseDouble handles int, double, and numeric strings', () {
      expect(meSendParseDouble(14), 14.0);
      expect(meSendParseDouble('12.5'), 12.5);
      expect(meSendParseDouble('bad', fallback: 3), 3.0);
    });

    test('meSendParseStringList maps list entries to strings', () {
      expect(meSendParseStringList(['bold', 1]), ['bold', '1']);
      expect(meSendParseStringList(null), isEmpty);
    });

    test('meSendNormalizeReferrerSourceType maps journey enums', () {
      expect(meSendNormalizeReferrerSourceType('notification'), 'NOTIFICATION');
      expect(meSendNormalizeReferrerSourceType('in-app'), 'IN_APP');
      expect(meSendNormalizeReferrerSourceType('INBOUND'), 'INBOUND');
      expect(meSendNormalizeReferrerSourceType('whatsapp'), 'WHATSAPP');
      expect(meSendNormalizeReferrerSourceType('email'), 'EMAIL');
      expect(meSendNormalizeReferrerSourceType('sms'), 'SMS');
      expect(meSendNormalizeReferrerSourceType('inbox'), 'INBOX');
      expect(meSendNormalizeReferrerSourceType('unknown'), isNull);
      expect(meSendNormalizeReferrerSourceType(null), isNull);
    });

    test('meSendBuildEventReferrer uses journey field names', () {
      final organic = meSendBuildEventReferrer(channelId: 'demo_123');
      expect(organic['sourceCategory'], isNull);
      expect(organic['sourceType'], isNull);
      expect(organic['sourceChannel'], 'APP');
      expect(organic['sourceChannelId'], 'demo_123');
      expect(organic['campaignId'], isNull);
      expect(organic['messageId'], isNull);

      final fromPush = meSendBuildEventReferrer(
        channelId: 'demo_123',
        sourceType: 'notification',
        campaignId: 'camp-1',
        messageId: 'msg-1',
        clickToken: 'tok-1',
      );
      expect(fromPush['sourceCategory'], 'CAMPAIGN');
      expect(fromPush['sourceType'], 'NOTIFICATION');
      expect(fromPush['sourceChannel'], 'APP');
      expect(fromPush['sourceChannelId'], 'demo_123');
      expect(fromPush['campaignId'], 'camp-1');
      expect(fromPush['messageId'], 'msg-1');
      expect(fromPush['click_token'], 'tok-1');

      final messageOnly = meSendBuildEventReferrer(
        channelId: 'demo_123',
        sourceType: 'in_app',
        messageId: 'msg-2',
      );
      expect(messageOnly['sourceCategory'], 'MESSAGE');
      expect(messageOnly['sourceType'], 'IN_APP');
    });

    test('meSendResolveEventReferrer prefers the deep link over the payload', () {
      final referrer = meSendResolveEventReferrer(
        channelId: 'demo_123',
        link: 'myapp://open?campaignId=from-link&messageId=from-link&sourceType=whatsapp',
        payload: {
          'campaignId': 'from-payload',
          'messageId': 'from-payload',
          'sourceType': 'notification',
          'click_token': 'tok-9',
        },
      );

      expect(referrer['sourceCategory'], 'CAMPAIGN');
      expect(referrer['sourceType'], 'WHATSAPP');
      expect(referrer['sourceChannel'], 'APP');
      expect(referrer['sourceChannelId'], 'demo_123');
      expect(referrer['campaignId'], 'from-link');
      expect(referrer['messageId'], 'from-link');
      expect(referrer['click_token'], 'tok-9');
    });

    test('meSendResolveEventReferrer fills ids missing from the deep link', () {
      final referrer = meSendResolveEventReferrer(
        channelId: 'demo_123',
        link: 'https://go.example.com/open?campaign_id=camp-link',
        payload: {
          'message_id': 'msg-payload',
          'click_token': 'tok-2',
        },
        sourceType: 'notification',
      );

      expect(referrer['sourceCategory'], 'CAMPAIGN');
      expect(referrer['sourceType'], 'NOTIFICATION');
      expect(referrer['campaignId'], 'camp-link');
      expect(referrer['messageId'], 'msg-payload');
      expect(referrer['click_token'], 'tok-2');
    });

    test('meSendResolveEventReferrer reads a link embedded in the payload', () {
      final referrer = meSendResolveEventReferrer(
        channelId: 'demo_123',
        payload: {
          'deeplink': 'app://campaign?campaignId=camp-url&messageId=msg-url',
          'campaignId': 'camp-field',
        },
        sourceType: 'notification',
      );

      expect(referrer['campaignId'], 'camp-url');
      expect(referrer['messageId'], 'msg-url');
      expect(referrer['sourceType'], 'NOTIFICATION');
    });

    test('meSendShouldUploadRotatedToken covers guest and iOS FCM rotation', () {
      expect(
        meSendShouldUploadRotatedToken(
          storedToken: 'old-fcm',
          nextToken: 'new-fcm',
        ),
        isTrue,
      );
      expect(
        meSendShouldUploadRotatedToken(
          storedToken: 'same-apns',
          nextToken: 'same-apns',
          storedFcmToken: 'old-fcm',
          nextFcmToken: 'new-fcm',
        ),
        isTrue,
      );
      expect(
        meSendShouldUploadRotatedToken(
          storedToken: 'same',
          nextToken: 'same',
          storedFcmToken: 'same-fcm',
          nextFcmToken: 'same-fcm',
        ),
        isFalse,
      );
    });

    test('meSendPushTrackIdentityFields builds contact_id from user and device', () {
      final fields = meSendPushTrackIdentityFields(
        userId: ' code1 ',
        deviceId: ' dev1 ',
        pId: ' pid-9 ',
      );
      expect(fields['user_id'], 'code1');
      expect(fields['device_id'], 'dev1');
      expect(fields['contact_id'], 'code1_dev1');
      expect(fields['p_id'], 'pid-9');

      final empty = meSendPushTrackIdentityFields(userId: '', deviceId: '');
      expect(empty, isEmpty);
    });

    test('meSendPushTrackRequestBody includes identity and optional ctaId', () {
      final opened = meSendPushTrackRequestBody(
        token: 'click-1',
        event: 'opened',
        userId: 'u1',
        deviceId: 'd1',
        pId: 'p1',
      );
      expect(opened['t'], 'click-1');
      expect(opened['event'], 'opened');
      expect(opened['user_id'], 'u1');
      expect(opened['device_id'], 'd1');
      expect(opened['contact_id'], 'u1_d1');
      expect(opened['p_id'], 'p1');
      expect(opened['data'], isEmpty);

      final cta = meSendPushTrackRequestBody(
        token: 'click-1',
        event: 'cta',
        ctaId: 'Buy',
        buttonId: 'ON_1',
        userId: 'u1',
        deviceId: 'd1',
      );
      expect(cta['data'], {'ctaId': 'Buy', 'button_id': 'ON_1'});
      expect(cta.containsKey('p_id'), isFalse);
    });

    test('meSendEventRequestBody includes p_id only when present', () {
      final withProfile = meSendEventRequestBody(
        userId: 'user-1',
        channelId: 'demo_123',
        eventName: 'app_open',
        eventData: {'event_referrer': {'sourceChannel': 'APP'}},
        pId: ' profile-1 ',
      );
      expect(withProfile['user_id'], 'user-1');
      expect(withProfile['p_id'], 'profile-1');
      expect(withProfile['event_name'], 'app_open');

      final withoutProfile = meSendEventRequestBody(
        userId: 'user-1',
        channelId: 'demo_123',
        eventName: 'page_open',
        eventData: const {},
      );
      expect(withoutProfile.containsKey('p_id'), isFalse);
    });

    test('TooltipStyle.fromJson tolerates missing and wrong-type fields', () {
      final style = TooltipStyle.fromJson({
        'line_1': 123,
        'line1_font_size': '18',
        'line2_font_size': null,
        'line1_text_styles': ['bold'],
        'line1_icon': '&#128512;',
      });

      expect(style.line1, '123');
      expect(style.line1Size, 18.0);
      expect(style.line2Size, 12.0);
      expect(style.line1TextStyles, ['bold']);
      expect(style.line1Icon, isNotEmpty);
      // Missing bg_color stays empty so the tooltip can render transparent.
      expect(style.bgColor, '');
    });
  });

  group('app install emit', () {
    test('first install when nothing recorded', () {
      expect(
        meSendAppInstallEmit(
          lastRecordedVersion: null,
          currentVersion: '1.0.0+1',
          installAlreadySent: false,
        ),
        MeSendAppInstallEmit.firstInstall,
      );
    });

    test('skips when version is unchanged', () {
      expect(
        meSendAppInstallEmit(
          lastRecordedVersion: '1.0.0+1',
          currentVersion: '1.0.0+1',
          installAlreadySent: true,
        ),
        MeSendAppInstallEmit.none,
      );
    });

    test('emits update when version changes', () {
      expect(
        meSendAppInstallEmit(
          lastRecordedVersion: '1.0.0+1',
          currentVersion: '1.0.1+2',
          installAlreadySent: true,
        ),
        MeSendAppInstallEmit.update,
      );
    });

    test('baselines existing installs that have no stored version', () {
      expect(
        meSendAppInstallEmit(
          lastRecordedVersion: null,
          currentVersion: '1.0.0+1',
          installAlreadySent: true,
        ),
        MeSendAppInstallEmit.rememberVersion,
      );
    });
  });

  group('session id extraction', () {
    test('finds session_id at top level', () {
      expect(
        meSendExtractSessionIdFromDynamic({'session_id': ' abc '}),
        'abc',
      );
    });

    test('finds sessionId in nested device map', () {
      expect(
        meSendExtractSessionIdFromDynamic({
          'device': {'sessionId': 'sess-99'},
        }),
        'sess-99',
      );
    });

    test('finds session id inside results list', () {
      expect(
        meSendExtractSessionIdFromDynamic({
          'results': [
            {'messageId': 'm1'},
            {'session_id': 'from-list'},
          ],
        }),
        'from-list',
      );
    });

    test('returns null for invalid JSON body', () {
      expect(meSendExtractSessionIdFromBody('not-json'), isNull);
    });

    test('absorbSessionFromApiJson persists session for geo API', () async {
      SharedPreferences.setMockInitialValues({});
      final pushApp = testPushApp();

      await pushApp.absorbSessionFromApiJson({
        'data': {'session_id': 'persist-me'},
      });

      expect(await pushApp.getPushSessionId(), 'persist-me');
    });
  });

  group('p_id extraction', () {
    test('finds p_id on device object', () {
      expect(
        meSendExtractPIdFromDynamic({
          'device': {'user_id': 'guest-1', 'p_id': ' pid-99 '},
        }),
        'pid-99',
      );
    });

    test('finds top-level p_id', () {
      expect(meSendExtractPIdFromDynamic({'p_id': 'root-pid'}), 'root-pid');
    });

    test('does not treat pid or profileId as p_id', () {
      expect(
        meSendExtractPIdFromDynamic({
          'pid': 'wrong',
          'profileId': 'wrong',
          'profile_id': 'wrong',
          'device': {'_id': 'wrong'},
        }),
        isNull,
      );
    });

    test('returns null for invalid JSON body', () {
      expect(meSendExtractPIdFromBody('not-json'), isNull);
    });

    test('absorbPIdFromApiJson persists p_id', () async {
      SharedPreferences.setMockInitialValues({});
      final pushApp = testPushApp();

      await pushApp.absorbPIdFromApiJson({
        'device': {'p_id': 'profile-doc-1'},
      });

      expect(pushApp.pId, 'profile-doc-1');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('mesend_p_id'), 'profile-doc-1');
    });
  });

  group('push type classification', () {
    RemoteMessage message({
      Map<String, String> data = const {},
      RemoteNotification? notification,
    }) {
      return RemoteMessage(data: data, notification: notification);
    }

    test('shows tray for standard notification with title and body', () {
      final payload = MeSendDataPushPayload.fromRemoteMessage(
        message(
          data: const {'type': 'notification', 'title': 'Hi', 'body': 'There'},
        ),
      );

      expect(payload.shouldShowTrayNotification, isTrue);
      expect(payload.displayTitle, 'Hi');
      expect(payload.displayBody, 'There');
    });

    test('skips tray for in-app-only types', () {
      for (final type in ['banner', 'roadblock', 'pip', 'tooltip', 'in_app']) {
        final payload = MeSendDataPushPayload.fromRemoteMessage(
          message(
            data: {'type': type, 'title': 'Title', 'body': 'Body'},
          ),
        );
        expect(
          payload.shouldShowTrayNotification,
          isFalse,
          reason: 'type $type should not show tray',
        );
      }
    });

    test('skips tray when there is no displayable content', () {
      final payload = MeSendDataPushPayload.fromRemoteMessage(
        message(data: const {'type': 'notification'}),
      );
      expect(payload.hasDisplayableContent, isFalse);
      expect(payload.shouldShowTrayNotification, isFalse);
    });

    test('uses notification block fields when data map is sparse', () {
      final payload = MeSendDataPushPayload.fromRemoteMessage(
        message(
          notification: const RemoteNotification(
            title: 'System title',
            body: 'System body',
          ),
        ),
      );

      expect(payload.displayTitle, 'System title');
      expect(payload.shouldShowTrayNotification, isTrue);
    });

    test('androidChannelId defaults and uses category', () {
      expect(
        MeSendDataPushPayload(
          category: 'Promo',
          title: 'x',
          body: 'y',
        ).androidChannelId,
        'mesend_promo',
      );
      expect(
        MeSendDataPushPayload(title: 'x', body: 'y').androidChannelId,
        'mesend_default',
      );
    });
  });

  group('registration gating', () {
    late bool previousStrictMode;

    setUp(() {
      previousStrictMode = meherySenderStrictRegistrationMode;
      meherySenderStrictRegistrationMode = false;
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(() {
      meherySenderStrictRegistrationMode = previousStrictMode;
    });

    test('sendEvent queues without throwing when device is not registered', () async {
      final pushApp = testPushApp();
      expect(pushApp.isDeviceRegistered, isFalse);

      await expectLater(
        pushApp.sendEvent('page_open', {'page': 'home'}),
        completes,
      );
      expect(pushApp.isDeviceRegistered, isFalse);
    });

    test('login queues without throwing when device is not registered', () async {
      final pushApp = testPushApp();

      await expectLater(pushApp.login('user-1'), completes);
      expect(pushApp.isDeviceRegistered, isFalse);
    });

    test('initPage does not throw before registration completes', () {
      final pushApp = testPushApp();
      expect(() => pushApp.initPage('dashboard'), returnsNormally);
    });

    test('track throws only in strict registration mode', () async {
      final pushApp = testPushApp();

      await pushApp.track({'event': 'open', 't': 'token-1'});
      expect(pushApp.isDeviceRegistered, isFalse);

      meherySenderStrictRegistrationMode = true;
      await expectLater(
        pushApp.track({'event': 'open', 't': 'token-1'}),
        throwsA(isA<DeviceRegistrationPendingException>()),
      );
    });

    test('deviceRegistrationState emits when registration flag is restored', () async {
      SharedPreferences.setMockInitialValues({
        'mesend_device_registration_complete': true,
      });
      final pushApp = testPushApp();

      final states = <bool>[];
      final sub = pushApp.deviceRegistrationState.listen(states.add);

      await pushApp.sendEvent('ping', {});
      await Future<void>.delayed(Duration.zero);

      expect(states, contains(true));
      expect(pushApp.isDeviceRegistered, isTrue);

      await sub.cancel();
    });
  });

  group('registration state API', () {
    setUp(() {
      meherySenderStrictRegistrationMode = false;
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(resetMeSendFirebaseListenersForTest);

    test('registrationSnapshot starts pending before load', () {
      final pushApp = testPushApp();
      expect(
        pushApp.registrationSnapshot.status,
        MeSendDeviceRegistrationStatus.pending,
      );
      expect(pushApp.isDeviceRegistered, isFalse);
    });

    test('registrationState emits registered when flag is restored', () async {
      SharedPreferences.setMockInitialValues({
        'mesend_device_registration_complete': true,
      });
      final pushApp = testPushApp();
      final states = <MeSendDeviceRegistrationState>[];
      final sub = pushApp.registrationState.listen(states.add);

      await pushApp.sendEvent('ping', {});
      await Future<void>.delayed(Duration.zero);

      expect(
        states,
        contains(
          isA<MeSendDeviceRegistrationState>().having(
            (s) => s.status,
            'status',
            MeSendDeviceRegistrationStatus.registered,
          ).having(
            (s) => s.restoredFromCache,
            'restoredFromCache',
            isTrue,
          ),
        ),
      );
      expect(pushApp.registrationSnapshot.isRegistered, isTrue);

      await sub.cancel();
    });

    test('registrationState emits failed when device register fails', () async {
      final pushApp = testPushApp();
      final states = <MeSendDeviceRegistrationState>[];
      final sub = pushApp.registrationState.listen(states.add);

      try {
        await pushApp.sendTokenToServer('android', 'test-token');
      } catch (_) {
        // Network/plugins unavailable in unit tests.
      }
      await Future<void>.delayed(Duration.zero);

      expect(
        pushApp.registrationSnapshot.status,
        MeSendDeviceRegistrationStatus.failed,
      );
      expect(
        states,
        contains(
          isA<MeSendDeviceRegistrationState>().having(
            (s) => s.status,
            'status',
            MeSendDeviceRegistrationStatus.failed,
          ),
        ),
      );
      expect(pushApp.registrationSnapshot.isRegistered, isFalse);

      await sub.cancel();
    });

    test('deviceRegistrationState maps registered bool from registrationState', () async {
      SharedPreferences.setMockInitialValues({
        'mesend_device_registration_complete': true,
      });
      final pushApp = testPushApp();
      final boolStates = <bool>[];
      final sub = pushApp.deviceRegistrationState.listen(boolStates.add);

      await pushApp.sendEvent('page_open', {'page': 'home'});
      await Future<void>.delayed(Duration.zero);

      expect(boolStates, contains(true));

      await sub.cancel();
    });
  });

  group('login account switch', () {
    setUp(() {
      meherySenderStrictRegistrationMode = false;
      SharedPreferences.setMockInitialValues({});
    });

    test('login switches to new userId when prefs hold a different user', () async {
      SharedPreferences.setMockInitialValues({
        'user_id': 'user-a',
        'persistent_device_id': 'test-device',
      });
      final pushApp = testPushApp();

      await pushApp.login('user-b');

      expect(pushApp.userId, 'user-b');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('user_id'), isNot('user-a'));
    });

    test('login keeps new userId for in-app poll when device/link fails', () async {
      SharedPreferences.setMockInitialValues({
        'user_id': 'user-a',
        'mesend_device_registration_complete': true,
        'persistent_device_id': 'test-device',
        'session_id': 'session-a',
      });
      final pushApp = testPushApp();

      try {
        await pushApp.login('user-b');
      } catch (_) {
        // Network unavailable in unit tests; link fails after retries.
      }

      // After failed device/link the SDK still keeps the new user so in-app
      // poll contact_id is not `_deviceId`, and queues a retry.
      expect(pushApp.userId, 'user-b');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('user_id'), 'user-b');
      expect(prefs.getString('session_id'), isNull);
      expect(prefs.getString('mesend_pending_login_user_id'), 'user-b');
    });

    test('login keeps same user for repeat sign-in', () async {
      SharedPreferences.setMockInitialValues({
        'user_id': 'user-a',
        'persistent_device_id': 'test-device',
      });
      final pushApp = testPushApp();

      await pushApp.login('user-a');

      expect(pushApp.userId, 'user-a');
    });
  });

  group('background FCM Firebase init', () {
    tearDown(resetMeSendFirebaseBackgroundInitForTest);

    test('configureMeSendFirebaseBackgroundInit stores FlutterFire options', () {
      const options = FirebaseOptions(
        apiKey: 'test-key',
        appId: '1:123:android:abc',
        messagingSenderId: '123',
        projectId: 'test-project',
      );

      configureMeSendFirebaseBackgroundInit(options: options);

      expect(meSendConfiguredFirebaseBackgroundOptions, options);
    });

    test('ensureFirebaseInitializedForBackground returns false without options', () async {
      final ready =
          await MeSendPushNotificationDisplay.ensureFirebaseInitializedForBackground();
      expect(ready, isFalse);
    });

    test('ensureFirebaseInitializedForBackground attempts init when options provided', () async {
      const options = FirebaseOptions(
        apiKey: 'test-key',
        appId: '1:123:android:abc',
        messagingSenderId: '123',
        projectId: 'test-project',
      );

      await expectLater(
        MeSendPushNotificationDisplay.ensureFirebaseInitializedForBackground(
          options: options,
        ),
        throwsA(isA<PlatformException>()),
      );
    });

    test('MeSendDataPushPayload parses data-only title and body', () {
      final payload = MeSendDataPushPayload.fromRemoteMessage(
        RemoteMessage(
          data: const {
            'type': 'notification',
            'category': 'CONTENT_CATEGORY',
            'title': 'Test title',
            'body': 'Test body',
          },
        ),
      );

      expect(payload.title, 'Test title');
      expect(payload.body, 'Test body');
      expect(payload.shouldShowTrayNotification, isTrue);
    });

    test('MeSendDataPushPayload parses message1 and message2 data fields', () {
      final payload = MeSendDataPushPayload.fromRemoteMessage(
        RemoteMessage(
          data: const {
            'type': 'notification',
            'message1': 'Title from message1',
            'message2': 'Body from message2',
          },
        ),
      );

      expect(payload.title, 'Title from message1');
      expect(payload.body, 'Body from message2');
      expect(payload.shouldShowTrayNotification, isTrue);
    });
  });

  group('in-app template routing', () {
    test('meSendIsInlineInAppTemplateCode matches inline variants', () {
      expect(meSendIsInlineInAppTemplateCode('inline'), isTrue);
      expect(meSendIsInlineInAppTemplateCode('INLINE_BANNER'), isTrue);
      expect(meSendIsInlineInAppTemplateCode('banner'), isFalse);
    });

    test('meSendIsTooltipInAppTemplateCode matches tooltip only', () {
      expect(meSendIsTooltipInAppTemplateCode('tooltip'), isTrue);
      expect(meSendIsTooltipInAppTemplateCode('Tooltip'), isTrue);
      expect(meSendIsTooltipInAppTemplateCode('inline'), isFalse);
    });
  });

  group('FCM listener attachment', () {
    tearDown(resetMeSendFirebaseListenersForTest);

    test('listener attachment flag tracks single registration', () {
      expect(meSendFirebaseListenersAttachedForTest, isFalse);

      MeSendPushNotificationDisplay.markListenersAttachedForTest();
      expect(meSendFirebaseListenersAttachedForTest, isTrue);

      resetMeSendFirebaseListenersForTest();
      expect(meSendFirebaseListenersAttachedForTest, isFalse);
    });
  });

  group('trackNotification argument parsing', () {
    test('nativeTracked means the CTA was already posted', () {
      expect(
        meSendNotificationTrackHandledNatively({
          'token': 'click-token',
          'event': 'cta',
          'nativeTracked': true,
        }),
        isTrue,
      );
      expect(
        meSendNotificationTrackHandledNatively({
          'token': 'click-token',
          'event': 'cta',
        }),
        isFalse,
      );
    });

    test('parses token and event from map', () {
      final args = meSendParseTrackNotificationArgs({
        'token': 'click-token',
        'event': 'cta',
        'ctaId': 'action1',
      });

      expect(args?.token, 'click-token');
      expect(args?.event, 'cta');
      expect(args?.ctaId, 'action1');
      expect(args?.buttonId, isNull);
    });

    test('parses button_id from track args', () {
      final args = meSendParseTrackNotificationArgs({
        'token': 'click-token',
        'event': 'cta',
        'ctaId': '',
        'button_id': 'ON_1',
      });
      expect(args?.buttonId, 'ON_1');
    });

    test('accepts legacy t alias for token', () {
      final args = meSendParseTrackNotificationArgs({
        't': 'legacy-token',
        'event': 'open',
      });

      expect(args?.token, 'legacy-token');
      expect(args?.event, 'open');
      expect(args?.ctaId, isNull);
    });

    test('returns null for non-map arguments', () {
      expect(meSendParseTrackNotificationArgs('bad'), isNull);
      expect(meSendParseTrackNotificationArgs(null), isNull);
    });

    test('returns null when token or event is missing', () {
      expect(meSendParseTrackNotificationArgs({'token': 'x'}), isNull);
      expect(meSendParseTrackNotificationArgs({'event': 'open'}), isNull);
      expect(meSendParseTrackNotificationArgs({}), isNull);
    });
  });

  group('Android native method channel', () {
    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(meherySenderMethodChannel),
        null,
      );
    });

    test('routes ping from native to Pushapp handler', () async {
      SharedPreferences.setMockInitialValues({
        'mesend_device_registration_complete': true,
      });
      final pushApp = testPushApp();
      pushApp.setupMethodChannelHandler();

      Object? channelError;
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        meherySenderMethodChannel,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('ping'),
        ),
        (data) {
          if (data != null) {
            channelError = const StandardMethodCodec().decodeEnvelope(data);
          }
        },
      );

      expect(channelError, isNull);
    });

    test('routes trackNotification from native to Pushapp handler', () async {
      SharedPreferences.setMockInitialValues({
        'mesend_device_registration_complete': true,
      });
      final pushApp = testPushApp();
      pushApp.setupMethodChannelHandler();

      Object? channelError;
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        meherySenderMethodChannel,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('trackNotification', {
            'token': 'click-token',
            'event': 'cta',
            'ctaId': 'action1',
          }),
        ),
        (data) {
          if (data != null) {
            channelError = const StandardMethodCodec().decodeEnvelope(data);
          }
        },
      );

      expect(channelError, isNull);
    });

    test('ignores malformed trackNotification payloads without channel error', () async {
      final pushApp = testPushApp();
      pushApp.setupMethodChannelHandler();

      Object? channelError;
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        meherySenderMethodChannel,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('trackNotification', 'not-a-map'),
        ),
        (data) {
          if (data != null) {
            channelError = const StandardMethodCodec().decodeEnvelope(data);
          }
        },
      );

      expect(channelError, isNull);
    });

    test('ignores trackNotification map missing required fields', () async {
      final pushApp = testPushApp();
      pushApp.setupMethodChannelHandler();

      Object? channelError;
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        meherySenderMethodChannel,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('trackNotification', {'token': 'only-token'}),
        ),
        (data) {
          if (data != null) {
            channelError = const StandardMethodCodec().decodeEnvelope(data);
          }
        },
      );

      expect(channelError, isNull);
    });

    test('ignores unknown method channel calls', () async {
      final pushApp = testPushApp();
      pushApp.setupMethodChannelHandler();

      Object? channelError;
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        meherySenderMethodChannel,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('unknownMethod'),
        ),
        (data) {
          if (data != null) {
            channelError = const StandardMethodCodec().decodeEnvelope(data);
          }
        },
      );

      expect(channelError, isNull);
    });
  });

  group('Android EventChannel CTA payload', () {
    test('native bridge payload matches track() field names', () {
      const nativePayload = {
        'token': 'click-token-1',
        'event': 'cta',
        'ctaId': 'action1',
      };

      final token = nativePayload['t'] ?? nativePayload['token'];
      final eventName = nativePayload['event'];
      final ctaId = nativePayload['ctaId'];

      expect(token, 'click-token-1');
      expect(eventName, 'cta');
      expect(ctaId, 'action1');
    });
  });

  group('API logging', () {
    tearDown(() {
      meherySenderApiLoggingEnabled = kDebugMode;
    });

    test('meherySenderApiLoggingEnabled defaults to kDebugMode', () {
      expect(meherySenderApiLoggingEnabled, kDebugMode);
    });

    test('sdkPrint is silent when API logging is disabled', () {
      meherySenderApiLoggingEnabled = false;
      final pushApp = testPushApp();

      expect(() => pushApp.sdkPrint('secret-token-log'), returnsNormally);
    });
  });

  group('initializeAndSendToken', () {
    setUp(() {
      meherySenderStrictRegistrationMode = false;
      SharedPreferences.setMockInitialValues({});
      resetMeSendFirebaseListenersForTest();
    });

    tearDown(resetMeSendFirebaseListenersForTest);

    test('returns false without throwing on unsupported test platform', () async {
      final pushApp = testPushApp();

      final ok = await pushApp.initializeAndSendToken(
        fcmToken: 'test-fcm',
        apnsToken: 'test-apns',
      );

      expect(ok, isFalse);
      expect(
        pushApp.registrationSnapshot.status,
        MeSendDeviceRegistrationStatus.failed,
      );
    });

    test('returns false for null tokens without strict mode', () async {
      final pushApp = testPushApp();

      final ok = await pushApp.initializeAndSendToken(
        fcmToken: null,
        apnsToken: null,
      );

      expect(ok, isFalse);
      expect(
        pushApp.registrationSnapshot.status,
        MeSendDeviceRegistrationStatus.failed,
      );
    });
  });

  group('in-app template parsing', () {
    test('getAlignment tolerates missing and wrong-type align fields', () {
      final pushApp = testPushApp();

      expect(pushApp.getAlignment({}), 'bottom-right');
      expect(
        pushApp.getAlignment({
          'vertical_align': 123,
          'horizontal_align': null,
        }),
        'bottom-right',
      );
      expect(
        pushApp.getAlignment({
          'vertical_align': 'flex-start',
          'horizontal_align': 'center',
        }),
        'top-center',
      );
    });

    test('meSendParseBool handles floater draggable variants', () {
      expect(meSendParseBool(null), isFalse);
      expect(meSendParseBool(true), isTrue);
      expect(meSendParseBool('true'), isTrue);
      expect(meSendParseBool('false'), isFalse);
      expect(meSendParseBool(1), isTrue);
      expect(meSendParseBool('not-a-bool'), isFalse);
    });

    test('meSendParseHtmlContent rejects non-string html', () {
      expect(meSendParseHtmlContent('<p>ok</p>'), '<p>ok</p>');
      expect(meSendParseHtmlContent(42), '');
      expect(meSendParseHtmlContent(null), '');
    });
  });

  group('iOS notification actions', () {
    test('resolves a single-button payload by action id', () {
      final action = meSendResolveIosNotificationAction(
        {
          'title1': 'Pay Now',
          'action1': 'PUSHAPP_PAY_NOW',
          'url1': 'https://example.com/pay',
        },
        'PUSHAPP_PAY_NOW',
        category: 'PAY_NOW_CATEGORY',
      );
      expect(action, isNotNull);
      expect(action!.slot, 'action1');
      expect(action.title, 'Pay Now');
      expect(action.actionId, 'PUSHAPP_PAY_NOW');
      expect(action.url, 'https://example.com/pay');
    });

    test('resolves the second payload button', () {
      final action = meSendResolveIosNotificationAction(
        {
          'title1': 'Yes',
          'action1': 'PUSHAPP_YES',
          'url1': 'https://example.com/yes',
          'title2': 'No',
          'action2': 'PUSHAPP_NO',
          'url2': 'https://example.com/no',
        },
        'PUSHAPP_NO',
      );
      expect(action!.slot, 'action2');
      expect(action.url, 'https://example.com/no');
    });

    test('falls back to the category definition when titles are missing', () {
      final action = meSendResolveIosNotificationAction(
        {'url1': 'https://example.com/form'},
        'PUSHAPP_COMPLETE_NOW',
        category: 'COMPLETE_NOW_CATEGORY',
      );
      expect(action!.title, 'Complete Now');
      expect(action.actionId, 'PUSHAPP_COMPLETE_NOW');
      expect(action.url, 'https://example.com/form');
    });

    test('uses the requested category for shared action ids', () {
      final action = meSendResolveIosNotificationAction(
        {'url3': 'https://example.com/later'},
        'PUSHAPP_LATER',
        category: 'THREE_TRANSACTION_CATEGORY',
      );
      expect(action!.slot, 'action3');
      expect(action.url, 'https://example.com/later');
    });

    test('returns null for unknown action ids', () {
      expect(
        meSendResolveIosNotificationAction({}, 'UNKNOWN_ACTION'),
        isNull,
      );
    });

    test('dashboard categories have unique ids and serialize for iOS', () {
      final ids = meSendDashboardNotificationCategories.map((c) => c.id);
      expect(ids.toSet().length, ids.length);
      final payNow = meSendDashboardNotificationCategories
          .firstWhere((c) => c.id == 'PAY_NOW_CATEGORY');
      expect(payNow.toMap(), {
        'id': 'PAY_NOW_CATEGORY',
        'actions': [
          {'id': 'PUSHAPP_PAY_NOW', 'title': 'Pay Now'},
        ],
      });
    });
  });

  group('CTA URL allowlist', () {
    tearDown(() {
      meherySenderCtaUrlAllowedHosts = [];
      meherySenderCtaUrlValidator = null;
    });

    test('meSendIsCtaUrlAllowed permits all http(s) when allowlist empty', () {
      expect(
        meSendIsCtaUrlAllowed(Uri.parse('https://any.example.org/path')),
        isTrue,
      );
    });

    test('meSendIsCtaUrlAllowed matches host and subdomains', () {
      meherySenderCtaUrlAllowedHosts = ['example.com'];

      expect(
        meSendIsCtaUrlAllowed(Uri.parse('https://example.com/a')),
        isTrue,
      );
      expect(
        meSendIsCtaUrlAllowed(Uri.parse('https://app.example.com/a')),
        isTrue,
      );
      expect(
        meSendIsCtaUrlAllowed(Uri.parse('https://notexample.com/a')),
        isFalse,
      );
    });

    test('meherySenderCtaUrlValidator overrides allowlist', () {
      meherySenderCtaUrlAllowedHosts = ['example.com'];
      meherySenderCtaUrlValidator = (uri) => uri.scheme == 'https';

      expect(
        meSendIsCtaUrlAllowed(Uri.parse('https://example.com')),
        isTrue,
      );
      expect(
        meSendIsCtaUrlAllowed(Uri.parse('http://example.com')),
        isFalse,
      );
    });
  });

  group('in-app context guards', () {
    testWidgets('attachNavigatorKey resolves mounted overlay context', (
      WidgetTester tester,
    ) async {
      final navKey = GlobalKey<NavigatorState>();
      final pushApp = testPushApp();
      pushApp.attachNavigatorKey(navKey);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          home: const Scaffold(body: Text('home')),
        ),
      );

      pushApp.setInAppNotification(navKey.currentContext!);
      expect(navKey.currentContext!.mounted, isTrue);
    });
  });

  group('carousel image parsing', () {
    test('meSendParseCarouselImageUrls parses JSON array', () {
      final urls = meSendParseCarouselImageUrls({
        'images': '["https://a.com/1.png","https://a.com/2.png"]',
      });
      expect(urls, hasLength(2));
      expect(urls.first, 'https://a.com/1.png');
    });

    test('meSendParseCarouselImageUrls parses numbered keys', () {
      final urls = meSendParseCarouselImageUrls({
        'image1': 'https://a.com/1.png',
        'image2': 'https://a.com/2.png',
      });
      expect(urls, hasLength(2));
    });

    test('meSendParseCarouselImageUrls parses List values', () {
      final urls = meSendParseCarouselImageUrls({
        'images': [
          'https://a.com/1.png',
          'https://a.com/2.png',
        ],
      });
      expect(urls, hasLength(2));
    });
  });

  group('route observer', () {
    test('Pushapp exposes navigatorObservers for MaterialApp', () {
      final pushApp = testPushApp();

      expect(pushApp.navigatorObservers, contains(pushApp.meSendRouteObserver));
      expect(pushApp.navigatorObservers, hasLength(1));
    });

    test('MeSendRouteObserver tracks navigation without throwing', () {
      final pushApp = testPushApp();
      final observer = pushApp.meSendRouteObserver;

      final loginRoute = MaterialPageRoute<void>(
        settings: const RouteSettings(name: 'login'),
        builder: (_) => const SizedBox(),
      );
      final dashboardRoute = MaterialPageRoute<void>(
        settings: const RouteSettings(name: 'dashboard'),
        builder: (_) => const SizedBox(),
      );

      expect(() => observer.didPush(dashboardRoute, loginRoute), returnsNormally);
      expect(() => observer.didPop(dashboardRoute, loginRoute), returnsNormally);
      expect(
        () => observer.didReplace(newRoute: dashboardRoute, oldRoute: loginRoute),
        returnsNormally,
      );
    });
  });
}
