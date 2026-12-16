// @dodobit/harness-backend — embed the dodobit harness wasm core in Node.js
// backends. Typed TypeScript interfaces over the `abi_*` exports of
// vendor/harness.wasm.

export { HarnessBackend, startHarness, type HarnessOptions } from './backend.ts'
export { HarnessBackendError, unwrapEnvelope } from './errors.ts'
export type {
  AbiEnvelope,
  AgentNotification,
  AskQuestion,
  AttachmentRef,
  ContentBlock,
  DecisionAnswer,
  DecisionRequest,
  EmitFrame,
  ForkResult,
  HarnessConfig,
  HarnessEvent,
  InitResult,
  ReferenceCandidate,
  SessionMeta,
  SessionUsage,
  SendPart,
  SkillEntry,
  StatusInfo,
  StreamChunkWire,
  StreamFrame,
  TurnResult,
  UploadResult,
} from './types.ts'
