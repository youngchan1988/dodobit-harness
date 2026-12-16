// Skill-root list behind the wasm `skill_roots` exec op, shared with the
// embedder so the two sides can never drift (ported from the desktop host's
// skill-roots.mjs). Rank semantics follow the harness tiers: custom 300,
// plugin 350, user 400/500. `writable` marks the only root the skills
// manager may create/remove in (<dataDir>/skills); the wasm seam ignores the
// extra field. Roots are listed unconditionally — a missing directory simply
// contributes no skills to the walk.

import os from 'node:os'
import path from 'node:path'

export interface SkillRoot {
  path: string
  source: string
  rank: number
  writable: boolean
}

export function skillRootsFor(dataDir: string, pluginSkillDirs: string[] = []): SkillRoot[] {
  return [
    { path: path.join(dataDir, 'skills'), source: 'custom', rank: 300, writable: true },
    ...pluginSkillDirs.map((dir) => ({ path: dir, source: 'plugin', rank: 350, writable: false })),
    { path: path.join(os.homedir(), '.dsh', 'skills'), source: 'user', rank: 400, writable: false },
    { path: path.join(os.homedir(), '.agents', 'skills'), source: 'user', rank: 500, writable: false },
  ]
}
