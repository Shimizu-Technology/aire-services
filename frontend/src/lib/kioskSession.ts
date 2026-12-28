export const KIOSK_ACCESS_STORAGE_KEY = 'aire_kiosk_access_session'
export const KIOSK_EXIT_STORAGE_KEY = 'aire_kiosk_pending_exit'
const KIOSK_STORAGE_CHANGED = 'aire-kiosk-storage-changed'

export interface StoredKioskAccessSession {
  token: string
  expiresAt: string
  unlockedBy: string
}

function readStoredSession(): StoredKioskAccessSession | null {
  try {
    // Read the old per-tab storage during rollout. New sessions are shared
    // across tabs so opening another page cannot bypass the manager PIN flow.
    const raw = localStorage.getItem(KIOSK_ACCESS_STORAGE_KEY) ?? sessionStorage.getItem(KIOSK_ACCESS_STORAGE_KEY)
    return raw ? JSON.parse(raw) as StoredKioskAccessSession : null
  } catch {
    return null
  }
}

export function readKioskSession(): StoredKioskAccessSession | null {
  const session = readStoredSession()
  return session?.token && Date.parse(session.expiresAt) > Date.now() ? session : null
}

export function readPendingKioskExit() {
  try {
    return localStorage.getItem(KIOSK_EXIT_STORAGE_KEY)
  } catch {
    return null
  }
}

export function subscribeKioskStorage(onChange: () => void) {
  const onStorage = (event: StorageEvent) => {
    if (!event.key || event.key === KIOSK_ACCESS_STORAGE_KEY || event.key === KIOSK_EXIT_STORAGE_KEY) onChange()
  }
  window.addEventListener('storage', onStorage)
  window.addEventListener(KIOSK_STORAGE_CHANGED, onChange)
  return () => {
    window.removeEventListener('storage', onStorage)
    window.removeEventListener(KIOSK_STORAGE_CHANGED, onChange)
  }
}

export function storeKioskSession(session: StoredKioskAccessSession) {
  localStorage.setItem(KIOSK_ACCESS_STORAGE_KEY, JSON.stringify(session))
  sessionStorage.removeItem(KIOSK_ACCESS_STORAGE_KEY)
  window.dispatchEvent(new Event(KIOSK_STORAGE_CHANGED))
}

export function clearKioskSession(expectedToken?: string) {
  if (expectedToken && readStoredSession()?.token !== expectedToken) return false
  localStorage.removeItem(KIOSK_ACCESS_STORAGE_KEY)
  sessionStorage.removeItem(KIOSK_ACCESS_STORAGE_KEY)
  window.dispatchEvent(new Event(KIOSK_STORAGE_CHANGED))
  return true
}

export function beginKioskExit(expectedToken: string) {
  if (readPendingKioskExit() || readStoredSession()?.token !== expectedToken) return

  // Publish the restriction before removing the device token so other tabs
  // always see either the running clock or its pending exit.
  localStorage.setItem(KIOSK_EXIT_STORAGE_KEY, crypto.randomUUID())
  clearKioskSession(expectedToken)
}

export function finishKioskExit(exit: string) {
  const pending = readPendingKioskExit()
  if (pending && pending !== exit) return false

  // A tab may still carry its pre-rollout copy of an already turned-off clock.
  sessionStorage.removeItem(KIOSK_ACCESS_STORAGE_KEY)
  if (pending) localStorage.removeItem(KIOSK_EXIT_STORAGE_KEY)
  window.dispatchEvent(new Event(KIOSK_STORAGE_CHANGED))
  return true
}
