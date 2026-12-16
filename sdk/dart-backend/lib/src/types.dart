/// Wire types mirroring `sdk/typescript-backend/src/types.ts`.
library;

typedef Json = Map<String, dynamic>;

/// The harness configuration record (mode, provider, model, baseUrl, apiKey,
/// headers, compactionThreshold, plugins, mcp). Dynamic so unknown fields
/// survive a round trip.
typedef Config = Map<String, dynamic>;

class StatusInfo {
  final bool initialized;
  final int sessions;
  final String provider;
  final String model;
  final List<String> pluginTools;
  final List<String> pluginPromptSections;
  final List<String> mcpTools;

  const StatusInfo({
    required this.initialized,
    required this.sessions,
    required this.provider,
    required this.model,
    this.pluginTools = const [],
    this.pluginPromptSections = const [],
    this.mcpTools = const [],
  });

  factory StatusInfo.fromJson(Json json) => StatusInfo(
        initialized: json['initialized'] as bool? ?? false,
        sessions: (json['sessions'] as num?)?.toInt() ?? 0,
        provider: json['provider'] as String? ?? '',
        model: json['model'] as String? ?? '',
        pluginTools: stringList(json['pluginTools']),
        pluginPromptSections: stringList(json['pluginPromptSections']),
        mcpTools: stringList(json['mcpTools']),
      );
}

class SessionMeta {
  final String id;
  final String? cwd;
  final String? title;
  final int? createdAt;
  final int? updatedAt;
  final int? events;
  final String? forkedFrom;
  final Json raw;

  const SessionMeta({
    required this.id,
    this.cwd,
    this.title,
    this.createdAt,
    this.updatedAt,
    this.events,
    this.forkedFrom,
    this.raw = const {},
  });

  factory SessionMeta.fromJson(Json json) => SessionMeta(
        id: json['id'] as String? ?? '',
        cwd: json['cwd'] as String?,
        title: json['title'] as String?,
        createdAt: (json['createdAt'] as num?)?.toInt(),
        updatedAt: (json['updatedAt'] as num?)?.toInt(),
        events: (json['events'] as num?)?.toInt(),
        forkedFrom: json['forkedFrom'] as String?,
        raw: json,
      );
}

/// One durable session event; [raw] keeps the original JSON.
class HarnessEvent {
  final String type;
  final int seq;
  final int time;
  final Object? data;
  final String? surfaceOp;
  final Json raw;

  const HarnessEvent({
    required this.type,
    required this.seq,
    required this.time,
    this.data,
    this.surfaceOp,
    required this.raw,
  });

  factory HarnessEvent.fromJson(Json json) => HarnessEvent(
        type: json['type'] as String? ?? '',
        seq: (json['seq'] as num?)?.toInt() ?? 0,
        time: (json['time'] as num?)?.toInt() ?? 0,
        data: json['data'],
        surfaceOp: json['surfaceOp'] as String?,
        raw: json,
      );
}

class AgentNotification {
  final String name;
  final Json raw;

  const AgentNotification({required this.name, required this.raw});

  factory AgentNotification.fromJson(Json json) =>
      AgentNotification(name: json['name'] as String? ?? '', raw: json);
}

/// One frame from the `emit` host seam.
sealed class EmitFrame {
  const EmitFrame();

  static EmitFrame fromJson(Json json) {
    switch (json['type']) {
      case 'session-event':
        return SessionEventFrame(
          sessionId: json['sessionId'] as String? ?? '',
          event: HarnessEvent.fromJson((json['event'] as Json?) ?? const {}),
        );
      case 'agent-notification':
        return AgentNotificationFrame(
          sessionId: json['sessionId'] as String? ?? '',
          notification:
              AgentNotification.fromJson((json['notification'] as Json?) ?? const {}),
        );
      default:
        return WarningFrame(text: json['text'] as String? ?? json.toString());
    }
  }
}

class SessionEventFrame extends EmitFrame {
  final String sessionId;
  final HarnessEvent event;
  const SessionEventFrame({required this.sessionId, required this.event});
}

class AgentNotificationFrame extends EmitFrame {
  final String sessionId;
  final AgentNotification notification;
  const AgentNotificationFrame({required this.sessionId, required this.notification});
}

class WarningFrame extends EmitFrame {
  final String text;
  const WarningFrame({required this.text});
}

class DecisionBody {
  final String? toolName;
  final String? callId;
  final String? reason;
  final Object? questions;
  final Json raw;

  const DecisionBody({
    this.toolName,
    this.callId,
    this.reason,
    this.questions,
    this.raw = const {},
  });

  factory DecisionBody.fromJson(Json json) => DecisionBody(
        toolName: json['toolName'] as String?,
        callId: json['callId'] as String?,
        reason: json['reason'] as String?,
        questions: json['questions'],
        raw: json,
      );
}

class DecisionRequest {
  final int id;
  final String kind;
  final String sessionId;
  final DecisionBody body;

  const DecisionRequest({
    required this.id,
    required this.kind,
    required this.sessionId,
    required this.body,
  });

  factory DecisionRequest.fromJson(Json json) => DecisionRequest(
        id: (json['id'] as num?)?.toInt() ?? 0,
        kind: json['kind'] as String? ?? '',
        sessionId: json['sessionId'] as String? ?? '',
        body: DecisionBody.fromJson((json['body'] as Json?) ?? const {}),
      );
}

/// The answer to a [DecisionRequest]: an approval action, question answers,
/// or any other JSON the ABI accepts.
sealed class DecisionAnswer {
  const DecisionAnswer();

  Object toJson();

  static DecisionAnswer allow() => ActionDecision('allow');
  static DecisionAnswer reject() => ActionDecision('reject');
  static DecisionAnswer cancel() => ActionDecision('cancel');
  static DecisionAnswer answers(Object answers) => AnswersDecision(answers);
}

class ActionDecision extends DecisionAnswer {
  final String action;
  const ActionDecision(this.action);
  @override
  Object toJson() => {'action': action};
}

class AnswersDecision extends DecisionAnswer {
  final Object answers;
  const AnswersDecision(this.answers);
  @override
  Object toJson() => {'answers': answers};
}

/// One entry of a multi-part message.
class Part {
  final String type;
  final String? text;
  final String? receiptId;

  const Part.text(this.text) : type = 'text', receiptId = null;
  const Part.image(this.receiptId) : type = 'image', text = null;
  const Part.file(this.receiptId) : type = 'file', text = null;
}

class AttachmentRef {
  final String attachmentId;
  final String? mediaType;
  final int bytes;
  final int? width;
  final int? height;
  final String? name;

  const AttachmentRef({
    required this.attachmentId,
    this.mediaType,
    required this.bytes,
    this.width,
    this.height,
    this.name,
  });

  factory AttachmentRef.fromJson(Json json) => AttachmentRef(
        attachmentId: json['attachmentId'] as String? ?? '',
        mediaType: json['mediaType'] as String?,
        bytes: (json['bytes'] as num?)?.toInt() ?? 0,
        width: (json['width'] as num?)?.toInt(),
        height: (json['height'] as num?)?.toInt(),
        name: json['name'] as String?,
      );

  Json toJson() => {
        'attachmentId': attachmentId,
        if (mediaType != null) 'mediaType': mediaType,
        'bytes': bytes,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (name != null) 'name': name,
      };
}

class UploadResult {
  final String receiptId;
  final AttachmentRef attachment;
  const UploadResult({required this.receiptId, required this.attachment});
}

class ForkResult {
  final String sessionId;
  final String title;
  final String forkedFrom;
  final int inheritedEvents;

  const ForkResult({
    required this.sessionId,
    required this.title,
    required this.forkedFrom,
    required this.inheritedEvents,
  });

  factory ForkResult.fromJson(Json json) => ForkResult(
        sessionId: json['sessionId'] as String? ?? '',
        title: json['title'] as String? ?? '',
        forkedFrom: json['forkedFrom'] as String? ?? '',
        inheritedEvents: (json['inheritedEvents'] as num?)?.toInt() ?? 0,
      );
}

class SkillEntry {
  final String name;
  final String description;
  final String? whenToUse;
  final bool modelInvocable;
  final String? path;

  const SkillEntry({
    required this.name,
    required this.description,
    this.whenToUse,
    required this.modelInvocable,
    this.path,
  });

  factory SkillEntry.fromJson(Json json) => SkillEntry(
        name: json['name'] as String? ?? '',
        description: json['description'] as String? ?? '',
        whenToUse: json['whenToUse'] as String?,
        modelInvocable: json['modelInvocable'] as bool? ?? false,
        path: json['path'] as String?,
      );
}

class ReferenceCandidate {
  final String path;
  final String kind;
  const ReferenceCandidate({required this.path, required this.kind});

  factory ReferenceCandidate.fromJson(Json json) => ReferenceCandidate(
        path: json['path'] as String? ?? '',
        kind: json['kind'] as String? ?? 'file',
      );
}

class TurnResult {
  final String status;
  final Json raw;
  const TurnResult({required this.status, this.raw = const {}});

  factory TurnResult.fromJson(Json json) =>
      TurnResult(status: json['status'] as String? ?? '', raw: json);
}

class CreateSessionResult {
  final String sessionId;
  final int createdAt;
  const CreateSessionResult({required this.sessionId, required this.createdAt});

  factory CreateSessionResult.fromJson(Json json) => CreateSessionResult(
        sessionId: json['sessionId'] as String? ?? '',
        createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      );
}

List<String> stringList(Object? value) {
  if (value is List) {
    return value.whereType<String>().toList(growable: false);
  }
  return const [];
}
