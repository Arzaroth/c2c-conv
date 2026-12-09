// The newest lane line and history turn this browser has shown you, per room,
// so a badge counts what you missed rather than everything a greeting carries.
// localStorage can be missing or refuse a write: then nothing counts as missed.

interface Seen {
  f2f?: number
  history?: string
}

const KEY = `c2c-seen:${location.pathname}`

function load(): Seen {
  try {
    const raw = localStorage.getItem(KEY)
    return raw ? (JSON.parse(raw) as Seen) : {}
  } catch {
    return {}
  }
}

export function seen<K extends keyof Seen>(kind: K): Seen[K] {
  return load()[kind]
}

export function markSeen<K extends keyof Seen>(kind: K, value: NonNullable<Seen[K]>): void {
  const now = load()
  const before = now[kind]
  if (before !== undefined && before >= value) return
  now[kind] = value
  try {
    localStorage.setItem(KEY, JSON.stringify(now))
  } catch {}
}
