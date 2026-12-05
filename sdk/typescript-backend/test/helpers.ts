// Shared test helpers (not a test file): scratch dirs that clean themselves
// up, a harness that always gets closed, and a structured view of tool
// results so assertions read the tool's own text instead of regexing
// JSON-stringified event data.

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { after, type TestContext } from 'node:test'
import { startHarness, type EmitFrame, type HarnessBackend, type HarnessOptions } from '../src/index.ts'

// Scratch dirs made during this test file's run, removed once the file is done
// (each test file runs in its own process, so this list is per file).
const scratchDirs: string[] = []
after(() => {
  for (const dir of scratchDirs) fs.rmSync(dir, { recursive: true, force: true })
})

/** A fresh directory under the system temp dir; removed when the test file finishes. */
export function tempDir(prefix: string): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix))
  scratchDirs.push(dir)
  return dir
}

/**
 * Start a harness on a scratch data dir that is closed when the test ends —
 * including when an assertion fails. A leaked worker keeps the process alive,
 * which would stall the whole run instead of reporting the failure.
 */
export async function bootHarness(t: TestContext, options: Omit<HarnessOptions, 'dataDir'> & { dataDir?: string } = {}): Promise<HarnessBackend> {
  const backend = await startHarness({ dataDir: tempDir('dodobit-test-'), ...options })
  t.after(() => backend.close())
  return backend
}

export interface ToolOutcome {
  /** Whether the harness recorded the tool call as failed. */
  isError: boolean
  /** The tool's message text (what the model would read). */
  text: string
}

/** Every `tool/result` event in `frames`, in order, as the model saw it. */
export function toolOutcomes(frames: readonly EmitFrame[]): ToolOutcome[] {
  return frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .filter((frame) => frame.event.type === 'tool/result')
    .map((frame) => {
      const message = (frame.event.data?.message ?? {}) as { isError?: boolean; content?: { text?: string }[] }
      return {
        isError: message.isError === true,
        text: (message.content ?? []).map((block) => block.text ?? '').join(''),
      }
    })
}

/** The job id a `/shb` spawn announced (`started background job <id>`). */
export function spawnedJobId(spawn: ToolOutcome): string {
  const id = /started background job (\S+)/.exec(spawn.text)?.[1]
  if (!id) throw new Error(`no job id in the spawn result: "${spawn.text}"`)
  return id
}
