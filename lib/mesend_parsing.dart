import 'dart:convert';

/// Tenant subdomain + channel id sent to PushApp APIs.
class ParsedPushappId {
  final String tenant;
  final String channelId;
  const ParsedPushappId({required this.tenant, required this.channelId});
}

/// Preferred: full app id, e.g. `demo_1751694691225` — [ParsedPushappId.channelId]
/// is the entire string; [ParsedPushappId.tenant] is the substring before the first `_`.
///
/// Legacy: `tenant$rest` — split on the first `$` (previous SDK behavior).
ParsedPushappId parsePushappIdentifier(String identifier) {
  final trimmed = identifier.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('identifier must not be empty');
  }
  const legacySep = r'$';
  if (trimmed.contains(legacySep)) {
    final parts = trimmed.split(legacySep);
    final t = parts[0].trim();
    final c = parts.length > 1 ? parts[1].trim() : '';
    if (t.isEmpty || c.isEmpty) {
      throw ArgumentError(
        'Invalid identifier. Expected full app id (e.g. demo_1751694691225) or legacy tenant\$channel',
      );
    }
    return ParsedPushappId(tenant: t, channelId: c);
  }
  final channelId = trimmed;
  final us = trimmed.indexOf('_');
  final tenant = us >= 0 ? trimmed.substring(0, us) : trimmed;
  return ParsedPushappId(tenant: tenant, channelId: channelId);
}

String? meSendExtractSessionIdFromDynamic(dynamic decoded, [int depth = 0]) {
  if (depth > 12 || decoded == null || decoded is! Map) return null;
  final m = Map<String, dynamic>.from(decoded);
  for (final k in ['session_id', 'sessionId']) {
    final v = m[k];
    if (v != null && v.toString().trim().isNotEmpty) {
      return v.toString().trim();
    }
  }
  for (final nestKey in [
    'session',
    'data',
    'device',
    'payload',
    'meta',
    'result',
    'extra',
    'response',
  ]) {
    final nested = m[nestKey];
    if (nested is Map) {
      final found = meSendExtractSessionIdFromDynamic(nested, depth + 1);
      if (found != null) return found;
    }
  }
  final results = m['results'];
  if (results is List) {
    for (final item in results) {
      if (item is Map) {
        final found = meSendExtractSessionIdFromDynamic(
          Map<String, dynamic>.from(item),
          depth + 1,
        );
        if (found != null) return found;
      }
    }
  }
  return null;
}

String? meSendExtractPIdFromDynamic(dynamic decoded, [int depth = 0]) {
  if (depth > 12 || decoded == null || decoded is! Map) return null;
  final m = Map<String, dynamic>.from(decoded);
  final v = m['p_id'];
  if (v != null && v.toString().trim().isNotEmpty) {
    return v.toString().trim();
  }
  for (final nestKey in [
    'device',
    'data',
    'payload',
    'meta',
    'result',
    'extra',
    'response',
    'session',
  ]) {
    final nested = m[nestKey];
    if (nested is Map) {
      final found = meSendExtractPIdFromDynamic(nested, depth + 1);
      if (found != null) return found;
    }
  }
  final results = m['results'];
  if (results is List) {
    for (final item in results) {
      if (item is Map) {
        final found = meSendExtractPIdFromDynamic(
          Map<String, dynamic>.from(item),
          depth + 1,
        );
        if (found != null) return found;
      }
    }
  }
  return null;
}

String? meSendExtractPIdFromBody(String body) {
  try {
    return meSendExtractPIdFromDynamic(jsonDecode(body));
  } catch (_) {
    return null;
  }
}

String? meSendExtractSessionIdFromBody(String body) {
  try {
    return meSendExtractSessionIdFromDynamic(jsonDecode(body));
  } catch (_) {
    return null;
  }
}

Map<String, dynamic>? meSendCoerceMap(dynamic value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return Map<String, dynamic>.from(value);
  }
  return null;
}

String meSendParseString(dynamic value, {String fallback = ''}) {
  if (value == null) {
    return fallback;
  }
  if (value is String) {
    return value;
  }
  return value.toString();
}

String meSendParseHtmlContent(dynamic value) {
  if (value is String) {
    return value;
  }
  return '';
}

bool meSendParseBool(dynamic value, {bool fallback = false}) {
  if (value == null) {
    return fallback;
  }
  if (value is bool) {
    return value;
  }
  if (value is num) {
    return value != 0;
  }
  if (value is String) {
    final normalized = value.toLowerCase().trim();
    if (normalized == 'true' || normalized == '1' || normalized == 'yes') {
      return true;
    }
    if (normalized == 'false' || normalized == '0' || normalized == 'no') {
      return false;
    }
  }
  return fallback;
}

double meSendParseDouble(dynamic value, {double fallback = 0}) {
  if (value == null) {
    return fallback;
  }
  if (value is double) {
    return value;
  }
  if (value is int) {
    return value.toDouble();
  }
  if (value is num) {
    return value.toDouble();
  }
  if (value is String) {
    return double.tryParse(value.trim()) ?? fallback;
  }
  return fallback;
}

List<String> meSendParseStringList(dynamic value) {
  if (value is List) {
    return value.map((e) => e.toString()).toList();
  }
  return const [];
}

/// Parsed payload for native `trackNotification` [MethodChannel] calls.
class MeSendTrackNotificationArgs {
  const MeSendTrackNotificationArgs({
    required this.token,
    required this.event,
    this.ctaId,
    this.buttonId,
  });

  final String token;
  final String event;
  final String? ctaId;
  final String? buttonId;
}

/// True when native code already posted this notification track.
///
/// iOS records the CTA from the notification response while the Dart isolate
/// may still be paused. The later method-channel call must not post it again.
bool meSendNotificationTrackHandledNatively(dynamic arguments) {
  final map = meSendCoerceMap(arguments);
  if (map == null) {
    return false;
  }
  final flag = map['nativeTracked'];
  if (flag is bool) {
    return flag;
  }
  if (flag is String) {
    return flag.toLowerCase() == 'true';
  }
  return false;
}

/// Validates native `trackNotification` arguments without throwing.
///
/// Returns `null` when [arguments] is not a map or required fields are missing.
MeSendTrackNotificationArgs? meSendParseTrackNotificationArgs(dynamic arguments) {
  final map = meSendCoerceMap(arguments);
  if (map == null) {
    return null;
  }

  final token = meSendParseString(map['token'] ?? map['t']).trim();
  final event = meSendParseString(map['event']).trim();
  if (token.isEmpty || event.isEmpty) {
    return null;
  }

  final ctaRaw = map['ctaId'] ?? map['cta_id'];
  final ctaId = ctaRaw == null
      ? null
      : meSendParseString(ctaRaw).trim();
  final buttonRaw = map['button_id'] ?? map['buttonId'];
  final buttonId = buttonRaw == null
      ? null
      : meSendParseString(buttonRaw).trim();
  return MeSendTrackNotificationArgs(
    token: token,
    event: event,
    ctaId: ctaId != null && ctaId.isNotEmpty ? ctaId : null,
    buttonId: buttonId != null && buttonId.isNotEmpty ? buttonId : null,
  );
}

/// Whether an in-app template [code] is an inline slot (non-blocking).
bool meSendIsInlineInAppTemplateCode(String code) {
  return code.toLowerCase().contains('inline');
}

/// Whether an in-app template [code] is a tooltip (non-blocking for inline).
bool meSendIsTooltipInAppTemplateCode(String code) {
  return code.toLowerCase() == 'tooltip';
}

/// What [app_install] should do for this process vs last recorded host version.
enum MeSendAppInstallEmit {
  /// Same version (or no current version) — do not send.
  none,

  /// First install — send `app_install` with `updated: false`.
  firstInstall,

  /// Host app version changed — send `app_install` with `updated: true`.
  update,

  /// Install was already sent before version tracking existed; store current
  /// version without emitting (avoids a false update on SDK upgrade).
  rememberVersion,
}

MeSendAppInstallEmit meSendAppInstallEmit({
  required String? lastRecordedVersion,
  required String currentVersion,
  required bool installAlreadySent,
}) {
  final current = currentVersion.trim();
  final last = lastRecordedVersion?.trim();
  if (current.isEmpty) {
    if (last != null && last.isNotEmpty) {
      return MeSendAppInstallEmit.none;
    }
    return installAlreadySent
        ? MeSendAppInstallEmit.none
        : MeSendAppInstallEmit.firstInstall;
  }
  if (last != null && last.isNotEmpty && last == current) {
    return MeSendAppInstallEmit.none;
  }
  if (last == null || last.isEmpty) {
    return installAlreadySent
        ? MeSendAppInstallEmit.rememberVersion
        : MeSendAppInstallEmit.firstInstall;
  }
  return MeSendAppInstallEmit.update;
}

/// Normalizes journey `sourceType` to a known channel, or `null`.
///
/// Accepted values: `NOTIFICATION`, `IN_APP`, `INBOX`, `WHATSAPP`, `EMAIL`,
/// `SMS`, `INBOUND`, `OUTBOUND`.
String? meSendNormalizeReferrerSourceType(dynamic value) {
  final raw = meSendParseString(value).trim().toUpperCase().replaceAll('-', '_');
  if (raw.isEmpty) {
    return null;
  }
  if (raw == 'INAPP' || raw == 'IN_APP') {
    return 'IN_APP';
  }
  if (raw == 'WHATS_APP') {
    return 'WHATSAPP';
  }
  if (raw == 'E_MAIL') {
    return 'EMAIL';
  }
  const allowed = {
    'NOTIFICATION',
    'IN_APP',
    'INBOX',
    'WHATSAPP',
    'EMAIL',
    'SMS',
    'INBOUND',
    'OUTBOUND',
  };
  if (allowed.contains(raw)) {
    return raw;
  }
  return null;
}

/// Journey `event_referrer` for `app_open` / `app_enter`.
///
/// Always includes `sourceChannel: APP` and `sourceChannelId` when [channelId]
/// is set. Unknown attribution fields are explicit JSON `null`.
Map<String, dynamic> meSendBuildEventReferrer({
  required String channelId,
  String? sourceType,
  String? campaignId,
  String? messageId,
  String? clickToken,
}) {
  final campaign = (campaignId ?? '').trim();
  final message = (messageId ?? '').trim();
  final type = meSendNormalizeReferrerSourceType(sourceType);
  final channel = channelId.trim();

  String? sourceCategory;
  if (campaign.isNotEmpty) {
    sourceCategory = 'CAMPAIGN';
  } else if (message.isNotEmpty) {
    sourceCategory = 'MESSAGE';
  }

  final referrer = <String, dynamic>{
    'sourceCategory': sourceCategory,
    'sourceType': type,
    'sourceChannel': 'APP',
    'sourceChannelId': channel.isEmpty ? null : channel,
    'campaignId': campaign.isEmpty ? null : campaign,
    'messageId': message.isEmpty ? null : message,
  };
  final token = (clickToken ?? '').trim();
  if (token.isNotEmpty) {
    referrer['click_token'] = token;
  }
  return referrer;
}

const List<String> _meSendCampaignIdKeys = [
  'campaignId',
  'campaign_id',
  'campaign',
];

const List<String> _meSendMessageIdKeys = [
  'messageId',
  'message_id',
  'id',
];

const List<String> _meSendSourceTypeKeys = [
  'sourceType',
  'source_type',
  'referrer_type',
];

const List<String> _meSendClickTokenKeys = [
  'click_token',
  'clickToken',
  'token',
  't',
];

/// Payload keys that may carry the opening link. Checked before flat ids.
const List<String> _meSendReferrerLinkKeys = [
  'deeplink',
  'deep_link',
  'deepLink',
  'link',
  'notification_url',
  'notificationUrl',
  'url',
  'click_action',
];

/// Body-tap destination. Does not use `url1`/`url2`/`url3` (those are CTA buttons).
String meSendResolveNotificationOpenUrl(Map<String, dynamic>? data) {
  if (data == null || data.isEmpty) return '';
  const keys = [
    'notification_url',
    'notificationUrl',
    'deeplink',
    'deep_link',
    'deepLink',
    'click_url',
    'clickUrl',
    'landing_url',
    'landingUrl',
    'link',
    'url',
  ];
  for (final key in keys) {
    final value = meSendParseString(data[key]).trim();
    if (value.isEmpty) continue;
    if (value.contains('://') || value.startsWith('/')) {
      return value;
    }
  }
  return '';
}

/// Attribution pieces resolved from a deep link or a notification payload.
class MeSendReferrerFields {
  const MeSendReferrerFields({
    this.sourceType,
    this.campaignId,
    this.messageId,
    this.clickToken,
  });

  static const empty = MeSendReferrerFields();

  final String? sourceType;
  final String? campaignId;
  final String? messageId;
  final String? clickToken;
}

String? _meSendFirstKeyedString(Map<String, dynamic>? map, List<String> keys) {
  if (map == null) {
    return null;
  }
  for (final key in keys) {
    final value = meSendParseString(map[key]).trim();
    if (value.isNotEmpty) {
      return value;
    }
  }
  return null;
}

Map<String, dynamic>? _meSendNestedPayloadData(Map<String, dynamic>? map) {
  if (map == null) {
    return null;
  }
  final data = map['data'];
  final coerced = meSendCoerceMap(data);
  if (coerced != null) {
    return coerced;
  }
  if (data is String) {
    final trimmed = data.trim();
    if (trimmed.startsWith('{')) {
      try {
        return meSendCoerceMap(jsonDecode(trimmed));
      } catch (_) {
        return null;
      }
    }
  }
  return null;
}

/// `true` when [value] is an http(s) or custom-scheme link, not a bare token.
bool meSendLooksLikeReferrerLink(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null || !uri.hasScheme || uri.scheme.length < 2) {
    return false;
  }
  if (uri.scheme == 'http' || uri.scheme == 'https') {
    return uri.host.isNotEmpty;
  }
  return uri.host.isNotEmpty ||
      uri.path.isNotEmpty ||
      uri.queryParameters.isNotEmpty;
}

Map<String, String> _meSendReferrerQuery(Uri uri) {
  final params = Map<String, String>.from(uri.queryParameters);
  final fragment = uri.fragment.trim();
  if (fragment.contains('=')) {
    final raw = fragment.startsWith('?') ? fragment.substring(1) : fragment;
    try {
      Uri.splitQueryString(raw).forEach((key, value) {
        params.putIfAbsent(key, () => value);
      });
    } catch (_) {
      // Ignore a fragment that is not query-shaped.
    }
  }
  return params;
}

/// Reads campaign, message, source, and click token from a deep link.
MeSendReferrerFields meSendReferrerFieldsFromLink(String? link) {
  final trimmed = (link ?? '').trim();
  if (trimmed.isEmpty || !meSendLooksLikeReferrerLink(trimmed)) {
    return MeSendReferrerFields.empty;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) {
    return MeSendReferrerFields.empty;
  }
  final query = _meSendReferrerQuery(uri);
  return MeSendReferrerFields(
    sourceType: _meSendFirstKeyedString(query, _meSendSourceTypeKeys),
    campaignId: _meSendFirstKeyedString(query, _meSendCampaignIdKeys),
    messageId: _meSendFirstKeyedString(query, const [
      'messageId',
      'message_id',
    ]),
    clickToken: _meSendFirstKeyedString(query, const [
      'click_token',
      'clickToken',
    ]),
  );
}

/// Reads attribution fields from a payload map. Does not parse embedded links.
MeSendReferrerFields meSendReferrerFieldsFromMap(Map<String, dynamic>? payload) {
  if (payload == null || payload.isEmpty) {
    return MeSendReferrerFields.empty;
  }
  final nested = _meSendNestedPayloadData(payload);
  String? pick(List<String> keys) {
    return _meSendFirstKeyedString(payload, keys) ??
        _meSendFirstKeyedString(nested, keys);
  }

  return MeSendReferrerFields(
    sourceType: pick(_meSendSourceTypeKeys),
    campaignId: pick(_meSendCampaignIdKeys),
    messageId: pick(_meSendMessageIdKeys),
    clickToken: pick(_meSendClickTokenKeys),
  );
}

/// First deep link found on [payload], including a nested `data` object.
String? meSendFirstReferrerLink(Map<String, dynamic>? payload) {
  if (payload == null) {
    return null;
  }
  final nested = _meSendNestedPayloadData(payload);
  for (final source in [payload, nested]) {
    final link = _meSendFirstKeyedString(source, _meSendReferrerLinkKeys);
    if (link != null && meSendLooksLikeReferrerLink(link)) {
      return link;
    }
  }
  return null;
}

/// [primary] wins per field. Empty primary fields are filled from [fallback].
MeSendReferrerFields meSendMergeReferrerFields({
  required MeSendReferrerFields primary,
  required MeSendReferrerFields fallback,
}) {
  String? pick(String? first, String? second) {
    final preferred = (first ?? '').trim();
    if (preferred.isNotEmpty) {
      return preferred;
    }
    final alternate = (second ?? '').trim();
    return alternate.isEmpty ? null : alternate;
  }

  return MeSendReferrerFields(
    sourceType: pick(primary.sourceType, fallback.sourceType),
    campaignId: pick(primary.campaignId, fallback.campaignId),
    messageId: pick(primary.messageId, fallback.messageId),
    clickToken: pick(primary.clickToken, fallback.clickToken),
  );
}

/// Builds `event_referrer` with deep link values first, then payload fields.
///
/// [sourceType] is used only when neither the link nor the payload sets one.
/// [channelId] is the mobile app id (`sourceChannelId`).
Map<String, dynamic> meSendResolveEventReferrer({
  required String channelId,
  String? link,
  Map<String, dynamic>? payload,
  String? sourceType,
}) {
  final fromLink = meSendMergeReferrerFields(
    primary: meSendReferrerFieldsFromLink(link),
    fallback: meSendReferrerFieldsFromLink(meSendFirstReferrerLink(payload)),
  );
  final fields = meSendMergeReferrerFields(
    primary: fromLink,
    fallback: meSendReferrerFieldsFromMap(payload),
  );
  final resolvedType = (fields.sourceType ?? '').trim().isNotEmpty
      ? fields.sourceType
      : sourceType;

  return meSendBuildEventReferrer(
    channelId: channelId,
    sourceType: resolvedType,
    campaignId: fields.campaignId,
    messageId: fields.messageId,
    clickToken: fields.clickToken,
  );
}

/// Identity fields for `POST /pushapp/api/v1/notification/push/track`
/// (CTA and open). [contact_id] is `${userId}_${deviceId}`.
///
/// [userId] is the profile code. Empty values are omitted.
Map<String, dynamic> meSendPushTrackIdentityFields({
  required String userId,
  required String deviceId,
  String? pId,
}) {
  final uid = userId.trim();
  final did = deviceId.trim();
  final fields = <String, dynamic>{};
  if (uid.isNotEmpty) {
    fields['user_id'] = uid;
  }
  if (did.isNotEmpty) {
    fields['device_id'] = did;
  }
  if (uid.isNotEmpty && did.isNotEmpty) {
    fields['contact_id'] = '${uid}_$did';
  }
  final profileId = (pId ?? '').trim();
  if (profileId.isNotEmpty) {
    fields['p_id'] = profileId;
  }
  return fields;
}

/// Body for `POST /pushapp/api/v1/notification/push/track`.
/// `data` for push track. CTA always sends both template keys.
Map<String, dynamic> meSendPushTrackData({
  required String event,
  String? ctaId,
  String? buttonId,
}) {
  if (event.trim() != 'cta') {
    return <String, dynamic>{};
  }
  return <String, dynamic>{
    'ctaId': (ctaId ?? '').trim(),
    'button_id': (buttonId ?? '').trim(),
  };
}

Map<String, dynamic> meSendPushTrackRequestBody({
  required String token,
  required String event,
  String? ctaId,
  String? buttonId,
  String userId = '',
  String deviceId = '',
  String pId = '',
}) {
  return <String, dynamic>{
    't': token,
    'event': event,
    ...meSendPushTrackIdentityFields(
      userId: userId,
      deviceId: deviceId,
      pId: pId,
    ),
    'data': meSendPushTrackData(
      event: event,
      ctaId: ctaId,
      buttonId: buttonId,
    ),
  };
}

/// Body for `POST /pushapp/api/v1/event`.
///
/// [pId] is the profile document id. It is omitted when empty. It is not
/// [userId].
Map<String, dynamic> meSendEventRequestBody({
  required String userId,
  required String channelId,
  required String eventName,
  required Map<String, dynamic> eventData,
  String? pId,
}) {
  final body = <String, dynamic>{
    'user_id': userId,
    'channel_id': channelId,
    'event_name': eventName,
    'event_data': eventData,
  };
  final profileId = (pId ?? '').trim();
  if (profileId.isNotEmpty) {
    body['p_id'] = profileId;
  }
  return body;
}

/// `true` when a rotated push token should be sent to `POST /update/token`.
///
/// [nextToken] is the platform token (FCM on Android, APNs on iOS).
/// [nextFcmToken] is the iOS Firebase token, compared on its own so an FCM
/// rotation is uploaded even when APNs did not change.
bool meSendShouldUploadRotatedToken({
  required String? storedToken,
  required String? nextToken,
  String? storedFcmToken,
  String? nextFcmToken,
}) {
  final stored = (storedToken ?? '').trim();
  final next = (nextToken ?? '').trim();
  if (next.isNotEmpty && stored != next) {
    return true;
  }
  final storedFcm = (storedFcmToken ?? '').trim();
  final nextFcm = (nextFcmToken ?? '').trim();
  return nextFcm.isNotEmpty && storedFcm != nextFcm;
}

/// Image URLs for native Android/iOS carousel tray.
List<String> meSendParseCarouselImageUrls(Map<String, dynamic> data) {
  final urls = <String>{};

  void collect(dynamic value) {
    if (value == null) return;
    if (value is List) {
      for (final item in value) {
        collect(item);
      }
      return;
    }
    if (value is Map) return;
    final text = value.toString().trim();
    if (text.isEmpty) return;
    final parsed = _meSendParseArrayLikeUrls(text);
    if (parsed.isNotEmpty) {
      urls.addAll(parsed);
    } else if (_meSendLooksLikeHttpUrl(text)) {
      urls.add(text);
    }
  }

  const keyCandidates = [
    'images',
    'image_urls',
    'imageUrls',
    'imageUrl',
    'image_url',
    'image',
    'carousel_images',
    'carouselImages',
    'mesend_carousel_urls',
  ];
  for (final key in keyCandidates) {
    collect(data[key]);
  }

  final numbered = RegExp(
    r'^image(?:_url)?_?(\d+)$',
    caseSensitive: false,
  );
  for (final entry in data.entries) {
    if (!numbered.hasMatch(entry.key.toString())) continue;
    collect(entry.value);
  }

  return urls.take(3).toList(growable: false);
}

List<String> _meSendParseArrayLikeUrls(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const [];

  var normalized = _meSendDecodePushField(trimmed);
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    try {
      final decoded = jsonDecode(normalized);
      if (decoded is List) {
        return decoded
            .map((e) => _meSendDecodePushField(e.toString()).trim())
            .where(_meSendLooksLikeHttpUrl)
            .toList(growable: false);
      }
    } catch (_) {
      // Fall through.
    }
  }

  if (normalized.contains(',') ||
      normalized.contains('|') ||
      normalized.contains(';')) {
    return normalized
        .split(RegExp(r'[,|;]'))
        .map((part) => _meSendDecodePushField(part).trim())
        .where(_meSendLooksLikeHttpUrl)
        .toList(growable: false);
  }

  return _meSendLooksLikeHttpUrl(normalized) ? [normalized] : const [];
}

String _meSendDecodePushField(String raw) {
  var value = raw.trim();
  for (var i = 0; i < 3; i++) {
    if ((value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'"))) {
      value = value.substring(1, value.length - 1).trim();
    }
  }
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

bool _meSendLooksLikeHttpUrl(String value) {
  final v = value.trim().toLowerCase();
  return v.startsWith('http://') || v.startsWith('https://');
}
