// The shared-memory mailbox between the facade (main thread) and the harness
// worker: four i32 header slots followed by the decision-answer payload.
//
//   [0] cancel flag       main sets 1; the worker's llm seam checks it at
//                        dispatch entry and consumes it
//   [1] decision state    0 idle, 1 request posted (worker parks), 2 answer
//                        ready (main notifies)
//   [2] answer length     byte length of the payload, 0 = none
//   [3] llm child pid     while an openai dispatch child is running; lets the
//                        facade kill it on close(), since the worker is
//                        blocked in readSync on that child's pipes
//   [16..]                the answer JSON

export const SAB = {
  cancelFlag: 0,
  decisionState: 1,
  answerLength: 2,
  llmChildPid: 3,
  headerBytes: 16,
  payloadBytes: 256 * 1024,
} as const

export const SAB_TOTAL_BYTES = SAB.headerBytes + SAB.payloadBytes

/** A fresh, zeroed mailbox to hand to the worker through `workerData`. */
export function createMailbox(): SharedArrayBuffer {
  return new SharedArrayBuffer(SAB_TOTAL_BYTES)
}
