import { beginKioskExit, clearKioskSession, readKioskSession, readPendingKioskExit, storeKioskSession, subscribeKioskStorage, type StoredKioskAccessSession } from '../../lib/kioskSession'
import { clockTime, needsClockOutConfirm, workedMilliseconds, stoppedAt } from '../../lib/myTime'
import { guamDate } from '../../lib/timecards'
import { formatElapsed } from '../../lib/formatElapsed'
import { ConfirmDialog } from '../../components/ui'
import { outcomeUnknown } from '../../lib/api/timecards'
import { LiveTimer } from '../../components/ui/LiveTimer'
import { ClockActions } from '../../components/clock/ClockActions'
import { WorkChips } from '../../components/clock/WorkChips'
import PayrollCutoffNotice from '../../components/time-tracking/PayrollCutoffNotice'
import type { PayrollCutoffResponse } from '../../lib/api'
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react'
import { useKioskSignOut } from '../../components/auth/useKioskSignOut'
import { SignInButton, useClerk } from '@clerk/clerk-react'
import { api, type AireKioskActionResponse, type AireKioskEmployee, type ClockStatus, type TimeCategory } from '../../lib/api'
import { useAuthContext } from '../../contexts/AuthContext'
import { capabilitiesFor } from '../../lib/roles'
import KioskPayStubRequest from '../../components/pay-stubs/KioskPayStubRequest'

type KioskAction = 'clock_in' | 'clock_out' | 'start_break' | 'end_break' | 'switch_category'

const keypad = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '⌫', '0', 'CLR']
const PIN_LENGTH = 8
const PIN_DISPLAY_LENGTH = 6
const IDLE_RESET_MS = 30_000
const SUCCESS_RESET_MS = 8_000
const SESSION_LIMIT_MS = 5 * 60_000
const WARNING_MS = 10_000
const REQUEST_LIMIT_MS = 20_000

// A request that never answers must not leave the shared tablet stuck on a busy dialog.
function withinLimit<T>(request: Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout>
  const limit = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error('The request took too long')), REQUEST_LIMIT_MS)
  })
  return Promise.race([request, limit]).finally(() => clearTimeout(timer))
}
async function revokeUnusedDevice(session: StoredKioskAccessSession) {
  if (Date.parse(session.expiresAt) <= Date.now()) return
  try {
    const result = await withinLimit(api.revokeKioskSession(session.token))
    if (!result.error) return
  } catch {
    // A lost response is safe to retry because revocation is idempotent.
  }
  // Keep the unused token in memory only. The server enforces its expiry.
  setTimeout(() => void revokeUnusedDevice(session), 30_000)
}

const activeDeviceToken = () => readKioskSession()?.token ?? null

function formatActionLabel(action: KioskAction) {
  switch (action) {
    case 'clock_in':
      return 'Clock in'
    case 'clock_out':
      return 'Clock out'
    case 'start_break':
      return 'Start break'
    case 'end_break':
      return 'End break'
    case 'switch_category':
      return 'Switch work'
  }
}

function formatSuccessMessage(action: KioskAction, employee: AireKioskEmployee, category?: TimeCategory | null) {
  switch (action) {
    case 'clock_in':
      return `${employee.display_name} clocked in${category ? ` for ${category.name}` : ''}.`
    case 'clock_out':
      return `${employee.display_name} clocked out successfully.`
    case 'start_break':
      return `${employee.display_name} is now on break.`
    case 'end_break':
      return `${employee.display_name} is back from break.`
    case 'switch_category':
      return `${employee.display_name} switched to ${category?.name ?? 'new category'}.`
  }
}

function formatStatus(status: ClockStatus | null) {
  if (!status?.clocked_in) return 'Off the clock'
  if (status.status === 'on_break') return 'On break'
  return 'On the clock'
}

export default function AireKiosk() {
  const { isClerkEnabled } = useAuthContext()
  return isClerkEnabled ? <ClerkKiosk /> : <Kiosk signOut={async () => undefined} />
}

function ClerkKiosk() {
  const clerk = useClerk()
  const token = useSyncExternalStore(subscribeKioskStorage, activeDeviceToken)
  const { canRetry, retry } = useKioskSignOut(!!token)
  return <Kiosk signOut={() => { if (clerk.loaded) void clerk.signOut(() => undefined) }} retrySignOut={canRetry ? retry : undefined} />
}

function Kiosk({ signOut, retrySignOut }: { signOut: () => void; retrySignOut?: () => void }) {
  const [managerPin, setManagerPin] = useState('')
  const [lockError, setLockError] = useState('')
  const [earlier, setEarlier] = useState(false)
  const [stopTime, setStopTime] = useState('')
  const { isClerkEnabled, isSignedIn, userRole } = useAuthContext()
  const [cutoffNotice, setCutoffNotice] = useState<PayrollCutoffResponse | null>(null)
  const [pin, setPin] = useState('')
  const [employee, setEmployee] = useState<AireKioskEmployee | null>(null)
  const [kioskToken, setKioskToken] = useState<string | null>(null)
  const [categories, setCategories] = useState<TimeCategory[]>([])
  const [selectedCategoryId, setSelectedCategoryId] = useState<number | null>(null)
  const [status, setStatus] = useState<ClockStatus | null>(null)
  const [loading, setLoading] = useState(false)
  const [confirmUnlock, setConfirmUnlock] = useState(false)
  const [unlockError, setUnlockError] = useState('')
  const [locking, setLocking] = useState(false)
  const [confirmLock, setConfirmLock] = useState(false)
  const exitRequestedFor = useRef<string | null>(null)
  const [confirmSwitch, setConfirmSwitch] = useState(false)
  const [idleWarning, setIdleWarning] = useState<number | null>(null)
  const [confirmClockOut, setConfirmClockOut] = useState(false)
  const [actionsCooling, setActionsCooling] = useState(false)
  const coolingUntil = useRef(0)
  const inFlight = useRef(false)
  const [actionLoading, setActionLoading] = useState<KioskAction | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [success, setSuccess] = useState<string | null>(null)
  const [now, setNow] = useState(() => new Date())
  const [unlocking, setUnlocking] = useState(false)
  const [requestingStub, setRequestingStub] = useState(false)
  // "Pay stub requests at the kiosk" in Settings; off until an owner or admin turns it on.
  const [payStubRequestsEnabled, setPayStubRequestsEnabled] = useState(false)
  const [kioskAccessSession, setKioskAccessSession] = useState<StoredKioskAccessSession | null>(readKioskSession)
  const unlockGeneration = useRef(0)
  useLayoutEffect(() => {
    const abandonUnlock = () => {
      unlockGeneration.current += 1
      setUnlocking(false)
    }
    window.addEventListener('pagehide', abandonUnlock)
    return () => {
      unlockGeneration.current += 1
      window.removeEventListener('pagehide', abandonUnlock)
    }
  }, [])
  const verifiedPinRef = useRef('')
  const sessionGeneration = useRef(0)
  const warningRequestRef = useRef(0)
  const lastActivityRef = useRef(0)
  const employeeExpiresRef = useRef<number | null>(null)
  const successResetRef = useRef<ReturnType<typeof setTimeout> | null>(null)

  const maskedPin = useMemo(() => (pin.length ? '•'.repeat(pin.length) : '—'.repeat(PIN_DISPLAY_LENGTH)), [pin])

  const selectedCategory = useMemo(
    () => categories.find((category) => category.id === selectedCategoryId) ?? null,
    [categories, selectedCategoryId],
  )
  const kioskAccessToken = !isClerkEnabled ? null : kioskAccessSession?.token ?? null
  const kioskUnlocked = !isClerkEnabled || !!kioskAccessToken
  const canUnlockKiosk = !isClerkEnabled || (isSignedIn && capabilitiesFor(userRole).unlock_kiosk)
  const canViewKiosk = canUnlockKiosk || kioskUnlocked

  const clearSession = useCallback(() => {
    employeeExpiresRef.current = null
    lastActivityRef.current = Date.now()
    inFlight.current = false
    coolingUntil.current = 0
    setActionsCooling(false)
    setConfirmClockOut(false)
    setEarlier(false)
    setStopTime('')
    setConfirmSwitch(false)
    setIdleWarning(null)
    sessionGeneration.current += 1
    verifiedPinRef.current = ''
    warningRequestRef.current += 1
    setPin('')
    setCutoffNotice(null)
    setEmployee(null)
    setKioskToken(null)
    setCategories([])
    setSelectedCategoryId(null)
    setStatus(null)
    setLoading(false)
    setActionLoading(null)
    setError(null)
    setSuccess(null)
    setRequestingStub(false)
    setPayStubRequestsEnabled(false)
  }, [])

  useEffect(() => subscribeKioskStorage(() => {
    const session = readKioskSession()
    if (session?.token === kioskAccessSession?.token) return
    if (kioskAccessSession) {
      setConfirmLock(false)
      setManagerPin('')
      setLocking(false)
      clearSession()
    }
    setKioskAccessSession(session)
  }), [clearSession, kioskAccessSession])

  const lockDevice = useCallback((action?: KioskAction | null, uncertain = false) => {
    if (!kioskAccessSession) return
    // The clock ended while the manager who turned it on is still signed in here,
    // or after a supervisor asked to exit: finish sign-out before staff pages open.
    if (isSignedIn || exitRequestedFor.current === kioskAccessSession.token) {
      beginKioskExit(kioskAccessSession.token)
      return
    }
    if (!clearKioskSession(kioskAccessSession.token)) return
    setKioskAccessSession(null)
    setConfirmLock(false)
    clearSession()
    setError(uncertain
      ? 'This kiosk was locked by an admin. We could not confirm whether your action was saved. Ask a manager to check your time before trying again.'
      : action
      ? `This kiosk was locked by an admin. Your ${action === 'clock_in' ? 'clock-in' : action === 'clock_out' ? 'clock-out' : 'change'} wasn't saved.`
      : 'This kiosk was locked by an admin. Ask a manager to unlock it.')
  }, [clearSession, isSignedIn, kioskAccessSession])
  const sessionRefused = (result: { code?: string }) => result.code === 'kiosk_device_revoked'
  const endEmployeeSession = () => { clearSession(); setError('Please enter your PIN again.') }
  const employeeRefused = (result: { code?: string }) => result.code === 'kiosk_employee_session_refused'


  const clearExpiredKioskAccessSession = useCallback(() => {
    if (!kioskAccessSession) return
    if (new Date(kioskAccessSession.expiresAt).getTime() > Date.now()) return
    if (isSignedIn || exitRequestedFor.current === kioskAccessSession.token) {
      beginKioskExit(kioskAccessSession.token)
      return
    }

    if (!clearKioskSession(kioskAccessSession.token)) return
    setKioskAccessSession(null)
    setConfirmLock(false)
    clearSession()
  }, [clearSession, isSignedIn, kioskAccessSession])

  // Only deliberate session controls call this. A backdrop tap cannot renew identity.
  const bumpIdleTimer = useCallback(() => {
    if (employeeExpiresRef.current !== null && Date.now() >= employeeExpiresRef.current) {
      clearSession()
      return false
    }
    lastActivityRef.current = Date.now()
    // The final warning cannot be dismissed or extended beyond the PIN's hard deadline.
    if (employeeExpiresRef.current === null || employeeExpiresRef.current - Date.now() > WARNING_MS) {
      setIdleWarning(null)
    }
    return true
  }, [clearSession])

  useEffect(() => {
    if (!employee && !pin) return
    const timer = setInterval(() => {
      const deadline = Math.min(lastActivityRef.current + IDLE_RESET_MS + WARNING_MS, employeeExpiresRef.current ?? Infinity)
      const remaining = deadline - Date.now()
      if (remaining <= 0) clearSession()
      else setIdleWarning(remaining <= WARNING_MS ? Math.ceil(remaining / 1000) : null)
    }, 250)
    return () => clearInterval(timer)
  }, [employee, pin, clearSession])

  useEffect(() => {
    const timer = setInterval(() => setNow(new Date()), 1000)
    return () => clearInterval(timer)
  }, [])

  useEffect(() => {
    const timer = setTimeout(clearExpiredKioskAccessSession, 0)
    return () => clearTimeout(timer)
  }, [clearExpiredKioskAccessSession, kioskAccessSession])

  useEffect(() => {
    if (!kioskAccessSession) return

    const interval = setInterval(() => {
      clearExpiredKioskAccessSession()
    }, 60_000)

    return () => clearInterval(interval)
  }, [clearExpiredKioskAccessSession, kioskAccessSession])

  useEffect(() => {
    if (!success || requestingStub) return
    if (successResetRef.current) clearTimeout(successResetRef.current)
    successResetRef.current = setTimeout(() => {
      clearSession()
    }, SUCCESS_RESET_MS)

    return () => {
      if (successResetRef.current) clearTimeout(successResetRef.current)
    }
  }, [clearSession, success, requestingStub])

  useEffect(() => {
    if (!actionsCooling) return
    const timer = setTimeout(() => setActionsCooling(false), Math.max(0, coolingUntil.current - Date.now()))
    return () => clearTimeout(timer)
  }, [actionsCooling])

  const pauseActions = () => {
    coolingUntil.current = Date.now() + 1500
    setActionsCooling(true)
  }

  const applyResponse = (response: AireKioskActionResponse, forceCategory = false) => {
    setEmployee(response.employee)
    setStatus(response.current_status)
    setCategories(response.available_categories)
    if (forceCategory) {
      setSelectedCategoryId(response.time_entry.time_category?.id ?? response.current_status.time_category?.id ?? null)
    } else {
      setSelectedCategoryId((current) => current ?? response.time_entry.time_category?.id ?? response.current_status.time_category?.id ?? null)
    }
  }

  const press = (key: string) => {
    bumpIdleTimer()
    setError(null)
    setSuccess(null)

    if (employee) return
    if (key === 'CLR') {
      setPin('')
      return
    }
    if (key === '⌫') {
      setPin((value) => value.slice(0, -1))
      return
    }
    if (pin.length >= PIN_LENGTH) return
    setPin((value) => value + key)
  }

  // Optional warning reads cannot change the result of a clock command. Ignore
  // responses from an earlier employee or one superseded by an action in flight.
  const requestCutoffNotice = async (employeeToken: string) => {
    const request = ++warningRequestRef.current
    const result = await api.getPayrollCutoff(kioskAccessToken || '', employeeToken)
    if (request !== warningRequestRef.current) return
    if (sessionRefused(result)) { lockDevice(actionLoading); return }
    if (employeeRefused(result)) { endEmployeeSession(); return }
    setCutoffNotice(result.data ?? null)
  }

  const handleVerify = async () => {
    bumpIdleTimer()
    if (!kioskUnlocked) {
      setError('Kiosk is locked. Ask a manager or admin to unlock it first.')
      return
    }

    if (pin.length < 4) {
      setError('Enter your full staff PIN first.')
      return
    }

    setLoading(true)
    setError(null)
    setSuccess(null)

    const generation = sessionGeneration.current
    const result = await api.aireKioskVerify(pin, kioskAccessToken || '')
    if (generation !== sessionGeneration.current) return
    if (isClerkEnabled && kioskAccessSession && new Date(kioskAccessSession.expiresAt).getTime() <= Date.now()) {
      clearExpiredKioskAccessSession()
      return
    }
    if (sessionRefused(result)) { lockDevice(); return }
    if (result.error || !result.data) {
      setError(/invalid pin/i.test(result.error || '') ? "That PIN didn't match. Try again." : result.error || 'PIN verification failed.')
      setPin('')
      setLoading(false)
      return
    }

    employeeExpiresRef.current = Date.now() + SESSION_LIMIT_MS
    lastActivityRef.current = Date.now()
    verifiedPinRef.current = pin
    setEmployee(result.data.employee)
    setKioskToken(result.data.kiosk_token)
    setPayStubRequestsEnabled(result.data.pay_stub_requests_enabled === true)
    setStatus(result.data.current_status)
    setCategories(result.data.available_categories)
    let savedWork: number | null = null
    try { savedWork = Number(localStorage.getItem(`aire-last-work-${result.data.employee.id}`)) || null } catch { /* Storage is optional. */ }
    setSelectedCategoryId(
      result.data.current_status.time_category?.id
        ?? (result.data.available_categories.some(category => category.id === savedWork) ? savedWork : null)
        ?? (result.data.available_categories.length === 1 ? result.data.available_categories[0].id : null),
    )
    setPin('')
    setLoading(false)
    void requestCutoffNotice(result.data.kiosk_token)
  }

  const runAction = async (action: KioskAction, confirmed = false) => {
    if (!bumpIdleTimer()) return
    if (inFlight.current || Date.now() < coolingUntil.current) return
    if (!kioskUnlocked) {
      setError('Kiosk is locked. Ask a manager or admin to unlock it first.')
      return
    }

    if (!kioskToken || !employee) {
      setError('Session expired. Please enter your PIN again.')
      return
    }

    if (action === 'clock_in' && categories.length === 0) {
      setError('No work categories are assigned. Please ask an admin to assign your categories before clocking in.')
      return
    }

    if (action === 'clock_in' && !selectedCategoryId) {
      setError('Choose a work category before clocking in.')
      return
    }

    if (action === 'switch_category' && !confirmed) {
      setSuccess(null)
      setConfirmSwitch(true)
      return
    }
    const since = status?.session?.original_clock_in_at ?? status?.clock_in_at
    if (action === 'clock_out' && !confirmed && since && needsClockOutConfirm(since)) {
      bumpIdleTimer()
      setSuccess(null)
      setConfirmClockOut(true)
      return
    }
    setConfirmClockOut(false)
    inFlight.current = true

    warningRequestRef.current += 1
    setCutoffNotice(null)
    setActionLoading(action)
    setError(null)
    setSuccess(null)

    const request = (() => {
      switch (action) {
        case 'clock_in':
          return api.aireKioskClockIn(kioskAccessToken || '', kioskToken, selectedCategoryId)
        case 'clock_out':
          return api.aireKioskClockOut(kioskAccessToken || '', kioskToken, earlier && status?.clock_in_at ? stoppedAt(status.clock_in_at, stopTime)?.toISOString() : undefined)
        case 'start_break':
          return api.aireKioskStartBreak(kioskAccessToken || '', kioskToken)
        case 'end_break':
          return api.aireKioskEndBreak(kioskAccessToken || '', kioskToken)
        case 'switch_category':
          return api.aireKioskSwitchCategory(kioskAccessToken || '', kioskToken, selectedCategoryId!)
      }
    })()

    const generation = sessionGeneration.current
    const result = await request
    if (generation !== sessionGeneration.current) return
    setConfirmSwitch(false)
    if (sessionRefused(result)) { lockDevice(action); return }
    if (employeeRefused(result)) { endEmployeeSession(); return }
    if (result.error || !result.data) {
      const unknown = outcomeUnknown(result) || !result.error
      // Every refusal refreshes stale kiosk state; uncertain writes are never retried.
      const refreshed = await api.aireKioskVerify(verifiedPinRef.current, kioskAccessToken || '')
      if (generation !== sessionGeneration.current) return
      if (sessionRefused(refreshed)) { lockDevice(action, unknown); return }
      if (!refreshed.data || refreshed.error) {
        clearSession()
        setError('Could not check your clock status. Enter your PIN again before trying another action.')
        return
      }
      if (refreshed.data.employee.id !== employee.id) {
        clearSession()
        return
      }
      const current = refreshed.data.current_status
      const changed = current.clocked_in !== status?.clocked_in || current.status !== status?.status
        || current.entry_id !== status?.entry_id || current.time_category?.id !== status?.time_category?.id
      if (changed) {
        window.dispatchEvent(new Event('aire:clock-action'))
        pauseActions()
      }
      setStatus(current)
      setKioskToken(refreshed.data.kiosk_token)
      setCategories(refreshed.data.available_categories)
      setSelectedCategoryId(previous => (refreshed.data!.available_categories.length > 1
        && refreshed.data!.available_categories.some(category => category.id === previous) ? previous : null)
        ?? current.time_category?.id
        ?? (refreshed.data!.available_categories.length === 1 ? refreshed.data!.available_categories[0].id : null))
      setError(unknown
        ? 'The response was lost. Your clock status has been checked. Review it before trying again.'
        : result.error || `${formatActionLabel(action)} failed.`)
      inFlight.current = false
      setActionLoading(null)
      return
    }

    const data = result.data
    const savedCategory = data.time_entry.time_category?.id ?? data.current_status.time_category?.id
    if (savedCategory) {
      try { localStorage.setItem(`aire-last-work-${data.employee.id}`, String(savedCategory)) } catch { /* Storage is optional. */ }
    }
    inFlight.current = false
    pauseActions()
    window.dispatchEvent(new Event('aire:clock-action'))
    applyResponse(data, action === 'switch_category')
    const responseCategory = data.time_entry.time_category
      ? categories.find((category) => category.id === data.time_entry.time_category?.id) ?? selectedCategory
      : selectedCategory
    setEarlier(false)
    setStopTime('')
    setSuccess(action === 'clock_out'
      ? `${data.employee.display_name} clocked out — ${formatElapsed(Math.round((data.time_entry.hours + (status?.session?.completed_work_seconds ?? 0) / 3600) * 60) * 60_000, 'short')} ${data.time_entry.work_date === guamDate(new Date()) ? 'today' : 'this shift'}`
      : formatSuccessMessage(action, data.employee, responseCategory))
    setActionLoading(null)
    void requestCutoffNotice(kioskToken)
  }

  const handleUnlock = async () => {
    if (unlocking || readKioskSession() || readPendingKioskExit()) return
    if (!canUnlockKiosk) {
      setError('A manager or admin account is required to unlock this kiosk.')
      return
    }

    if (!isClerkEnabled) {
      setError(null)
      return
    }

    setUnlocking(true)
    setUnlockError('')
    setError(null)

    const generation = unlockGeneration.current
    const request = api.createAdminKioskSession().then(result => ({
      ...result,
      session: result.data && {
        token: result.data.kiosk_access_token,
        expiresAt: result.data.expires_at,
        unlockedBy: result.data.unlocked_by.full_name,
      },
    }))
    let result: Awaited<typeof request>
    try {
      result = await withinLimit(request)
    } catch {
      // If the server answers after we stopped waiting, turn off the unused clock.
      void request.then(late => { if (late.session) void revokeUnusedDevice(late.session) }, () => undefined)
      if (generation === unlockGeneration.current) {
        setUnlockError('Check your internet connection, then try again.')
        setUnlocking(false)
      }
      return
    }
    const abandoned = generation !== unlockGeneration.current || readPendingKioskExit() || readKioskSession()
    if (result.session && abandoned) void revokeUnusedDevice(result.session)
    if (generation !== unlockGeneration.current) return

    setUnlocking(false)
    if (result.error || !result.session) {
      setUnlockError(result.status
        ? result.error || 'Could not turn on the time clock. Try again.'
        : 'Check your internet connection, then try again.')
      return
    }
    setConfirmUnlock(false)
    if (!abandoned) storeKioskSession(result.session)
  }

  const handleLock = async () => {
    if (locking || (isClerkEnabled && (!kioskAccessToken || !/^\d{4,8}$/.test(managerPin)))) return
    setLockError('')
    if (!isClerkEnabled) {
      setManagerPin('')
      setConfirmLock(false)
      clearSession()
      return
    }

    setLocking(true)
    exitRequestedFor.current = kioskAccessToken
    const connectionError = 'Could not turn off the time clock. Check your internet connection, then try again.'
    try {
      const token = kioskAccessToken || ''
      const request = api.lockKiosk(token, managerPin)
      // An answer that arrives after we stopped waiting still turned this clock off.
      void request.then(late => { if (late.status === 204) beginKioskExit(token) }, () => undefined)
      const result = await withinLimit(request)
      if (result.status !== 204 && !sessionRefused(result)) {
        if (result.status) exitRequestedFor.current = null
        if (result.status === 429) {
          setLockError('Too many PIN tries. Wait 5 minutes, then try again.')
        } else if (result.error && /locked for now|try again after/i.test(result.error)) {
          setLockError(result.error)
        } else if (result.status === 403 || result.status === 422) {
          setLockError('Enter a supervisor or manager PIN and try again.')
          setManagerPin('')
        } else {
          setLockError(connectionError)
        }
        setLocking(false)
        return
      }
    } catch {
      setLockError(connectionError)
      setLocking(false)
      return
    }

    if (kioskAccessToken) beginKioskExit(kioskAccessToken)
  }

  const canClockIn = !!employee && !status?.clocked_in && status?.can_clock_in !== false && categories.length > 0 && selectedCategoryId !== null
  const canClockOut = !!employee && !!status?.clocked_in
  const canStartBreak = !!employee && status?.status === 'clocked_in'
  const canEndBreak = !!employee && status?.status === 'on_break'

  const currentCategoryId = status?.time_category?.id ?? null
  const canSwitchCategory = !!employee && !!status?.clocked_in && categories.length > 1
    && selectedCategoryId !== null && selectedCategoryId !== currentCategoryId

  const primaryAction: KioskAction = canEndBreak ? 'end_break' : status?.clocked_in ? 'clock_out' : 'clock_in'
  const primaryEnabled = canEndBreak || (status?.clocked_in ? canClockOut : canClockIn)
  const secondaryActions: KioskAction[] = [
    ...(canStartBreak ? ['start_break' as const] : []),
    ...(canEndBreak ? ['clock_out' as const] : []),
    ...(canSwitchCategory ? ['switch_category' as const] : []),
  ]

  const supervisorPanel = (
    <div className="mt-6 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-800 bg-slate-950/60 px-4 py-3 text-sm">
            <div>
              <p className="font-semibold text-white">
                Kiosk locked
              </p>
              <p className="mt-1 text-slate-400">
                {!isClerkEnabled
                  ? 'Local development mode is bypassing the admin unlock requirement.'
                  : kioskAccessSession
                    ? `Unlocked by ${kioskAccessSession.unlockedBy} until ${new Date(kioskAccessSession.expiresAt).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit', hour12: true })}.`
                    : 'A manager or admin unlocks this kiosk before staff can enter a PIN.'}
              </p>
            </div>
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 [&>button:last-child:nth-child(odd)]:col-span-full">
              {canUnlockKiosk ? (
                <button
                  onClick={() => { setUnlockError(''); setConfirmUnlock(true) }}
                  disabled={unlocking || (isClerkEnabled && !isSignedIn)}
                  className={`min-h-11 whitespace-normal text-balance max-w-full rounded-control px-4 py-2 text-sm font-semibold transition ${
                    unlocking || (isClerkEnabled && !isSignedIn)
                      ? 'cursor-not-allowed bg-slate-800 text-slate-500'
                      : 'bg-cyan-400 text-slate-950 hover:bg-cyan-300'
                  }`}
                >
                  {unlocking ? 'Unlocking…' : 'Unlock kiosk'}
                </button>
              ) : (
                <SignInButton mode="modal" forceRedirectUrl="/kiosk"><button className="min-h-11 px-4 py-2">Manager sign in</button></SignInButton>
              )}
            </div>
          </div>
  )

  if (!canViewKiosk) {
    return (
      <main className="min-h-screen break-words bg-slate-950 px-4 py-8 text-slate-100 md:px-6 [-webkit-tap-highlight-color:transparent]">
        <div className="mx-auto max-w-3xl">

          {error && <p role="alert" className="rounded-xl border border-amber-300 p-4">{error}</p>}
          <section className="mt-12 min-w-0 break-words rounded-3xl border border-slate-800 bg-slate-900/70 p-8 text-center shadow-2xl">
            <p className="text-sm font-semibold uppercase tracking-[0.13em] text-cyan-300">Aire Staff Kiosk</p>
            <h1 className="mt-4 text-3xl font-semibold tracking-tight text-white md:text-4xl">
              Manager or admin launch required
            </h1>
            <p className="mx-auto mt-4 max-w-2xl text-sm text-slate-300 md:text-base">
              This shared kiosk should only be opened by a manager or admin on the device that staff will use.
              Once a manager or admin unlocks it here, employees can enter their PIN until the kiosk is locked again or the unlock session expires.
            </p>
            <div className="mt-8 flex flex-col items-center justify-center gap-3 sm:flex-row">
              {!isClerkEnabled ? (
                <button className="min-h-11 px-4 py-2" onClick={signOut}>Sign out</button>
              ) : !isSignedIn ? (
                <SignInButton mode="modal" forceRedirectUrl="/kiosk" fallbackRedirectUrl="/kiosk">
                  <button className="min-h-11 whitespace-normal text-balance max-w-full rounded-control bg-cyan-400 px-5 py-3 text-sm font-semibold text-slate-950 transition hover:bg-cyan-300">
                    Manager or admin sign in
                  </button>
                </SignInButton>
              ) : (
                <>
                  <div className="rounded-control border border-amber-400/30 bg-amber-400/10 px-4 py-3 text-sm text-amber-100">
                    You are signed in, but only managers and admins can open this kiosk. Ask one to unlock it, or sign out and use a manager or admin account.
                  </div>
                  <button className="min-h-11 px-4 py-2" onClick={signOut}>Sign out</button>
                </>
              )}

            </div>
          </section>
        </div>
      </main>
    )
  }

  return (
    <main className="min-h-screen break-words bg-slate-950 text-slate-100 [-webkit-tap-highlight-color:transparent]">
      {kioskUnlocked && <div className="mx-auto max-w-6xl px-4 pt-4 md:px-6">
        <PayrollCutoffNotice key={employee?.id ?? 'shared'} kiosk={{ accessToken: kioskAccessToken || '', employeeToken: kioskToken || '', sessionKey: String(employee?.id ?? 'shared'), notice: cutoffNotice, onSessionRefused: (device) => { if (!inFlight.current) { if (device) lockDevice(); else endEmployeeSession() } } }} />
      </div>}
      {kioskUnlocked && <div className="mx-auto max-w-6xl px-4 md:px-6">
        <div className="flex flex-wrap items-center justify-between gap-x-6 gap-y-3 rounded-2xl border border-slate-800 bg-slate-900 px-4 py-3">
          <p className="text-sm text-slate-200">
            This device only opens the shared time clock. A supervisor can turn it off with their PIN.
          </p>
          {retrySignOut && (
            <button type="button" className="min-h-11 rounded-control border border-slate-500 px-3 py-2 text-sm font-semibold hover:border-cyan-300" onClick={retrySignOut}>
              Retry sign-out
            </button>
          )}
          <button
            type="button"
            className="min-h-11 rounded-control border border-slate-500 px-3 py-2 text-sm font-semibold text-slate-100 hover:border-cyan-300 hover:bg-slate-800"
            onClick={() => { setManagerPin(''); setLockError(''); setConfirmLock(true) }}
          >
            Turn off time clock on this device
          </button>
        </div>
      </div>}

      <div className={`mx-auto grid w-full gap-8 px-4 pb-8 pt-4 md:px-6 ${employee ? 'max-w-2xl' : 'max-w-6xl md:grid-cols-[1.15fr_1fr]'}`}>
        <section className={`min-w-0 order-2 md:order-1 rounded-3xl border border-slate-800 bg-slate-900/60 p-5 md:p-8 ${employee && !requestingStub ? 'pb-52 lg:pb-8' : ''}`}>
          {employee ? (
            <header className="flex items-center justify-between gap-3 text-sm">
              <h1 className="font-semibold text-cyan-300">AIRE kiosk</h1>
              <p className="tabular-nums text-slate-300">Guam · {clockTime(now)}</p>
            </header>
          ) : <>
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div>
              <p className="text-sm font-semibold uppercase tracking-[0.13em] text-cyan-300">Aire Staff Kiosk</p>
              <h1 className={`mt-2 text-3xl font-semibold tracking-tight text-white md:text-4xl ${employee ? 'hidden' : ''}`}>Clock in and out quickly</h1>
            </div>
            <div className="rounded-2xl border border-slate-700 bg-slate-950/80 px-4 py-3 text-right">
              <p className="text-sm uppercase tracking-[0.12em] text-slate-400">Guam Time</p>
              <p className="mt-1 text-lg font-semibold text-cyan-200">
                {now.toLocaleTimeString('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit', second: '2-digit', hour12: true })}
              </p>
              <p className="text-sm text-slate-400">
                {now.toLocaleDateString('en-US', { timeZone: 'Pacific/Guam', weekday: 'short', month: 'short', day: 'numeric', year: 'numeric' })}
              </p>
            </div>
          </div>

          <p className={`mt-3 max-w-xl text-sm text-slate-300 md:text-base ${employee ? 'hidden' : ''}`}>
            Enter your staff PIN to clock in or out.
          </p>
          </>}

          {!employee && !kioskUnlocked && supervisorPanel}

          <div className={employee && !requestingStub ? 'min-h-[calc(100svh-5rem)] lg:min-h-0' : undefined}>
          <div className={`mt-8 rounded-3xl border p-5 ${status?.clocked_in ? 'border-emerald-500/40 bg-emerald-500/10' : 'border-slate-800 bg-slate-950/70'}`}>
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div>
                <p className="text-sm font-semibold uppercase tracking-[0.12em] text-slate-400">Current employee</p>
                <p className="mt-1 text-2xl font-semibold text-white">{employee ? employee.full_name : 'Waiting for PIN'}</p>
                <p className="mt-1 text-sm text-cyan-200">{employee ? formatStatus(status) : ''}</p>
                {status?.clock_in_at && <div className="mt-3 text-4xl font-semibold text-white"><LiveTimer since={status.active_break_started_at || status.session?.original_clock_in_at || status.clock_in_at} label={status.status === 'on_break' ? 'Time on break' : 'Time since clock-in'} /></div>}
              </div>
              {employee && (
                <button
                  onClick={clearSession}
                  className="min-h-11 whitespace-normal text-balance max-w-full rounded-control border border-slate-700 px-4 py-2 text-sm font-semibold text-slate-200 transition hover:border-cyan-300 hover:bg-cyan-500/10"
                >
                  Not you? Reset
                </button>
              )}
            </div>

            {status?.schedule && (
              <p className="mt-4 text-sm text-slate-300">
                Scheduled today: <span className="font-semibold text-white">{status.schedule.start_time} – {status.schedule.end_time}</span>
              </p>
            )}

            {status?.time_category && (
              <p className="mt-2 text-sm text-slate-300">
                Current work type: <span className="font-semibold text-cyan-200">{status.time_category.name}</span>
              </p>
            )}
          </div>

          {employee && kioskToken && payStubRequestsEnabled && requestingStub ? (
            <KioskPayStubRequest
              kioskAccessToken={kioskAccessToken || ''}
              kioskToken={kioskToken}
              onActivity={bumpIdleTimer}
              onSessionRefused={(device) => device ? lockDevice() : endEmployeeSession()}
              onCancel={() => { bumpIdleTimer(); setRequestingStub(false) }}
              onSent={(message) => { setRequestingStub(false); setSuccess(message) }}
            />
          ) : !employee ? (
            <div className="mt-8 rounded-2xl border border-slate-800 bg-slate-900/50 px-4 py-4 text-sm text-slate-400">
              {kioskUnlocked ? 'Verify a PIN to get started.' : 'Unlock the kiosk first, then verify a PIN to get started.'}
            </div>
          ) : categories.length > 0 ? (
            <div className="mt-8 space-y-3">
              {status?.clocked_in && categories.length > 1 && (
                <p className="text-sm text-slate-400">Choose a work type, then tap Switch work.</p>
              )}
              {categories.length === 1 && <p className="text-sm text-slate-200">Working on: {categories[0].name}</p>}
              <WorkChips dark categories={categories} value={selectedCategoryId} onChange={id => { if (bumpIdleTimer()) setSelectedCategoryId(id) }} disabled={!!actionLoading} />
            </div>
          ) : (
            <div className="mt-8 rounded-2xl border border-slate-800 bg-slate-900/50 px-4 py-4 text-sm text-slate-300">
              No work categories assigned. Ask an admin to assign your categories before clocking in.
            </div>
          )}

          {employee && !requestingStub && <div className="mt-8"><ClockActions kiosk>
            <button onClick={() => runAction(primaryAction)} disabled={!primaryEnabled || !!actionLoading || loading || actionsCooling}
              className="min-h-14 w-full whitespace-normal text-balance max-w-full rounded-control bg-cyan-400 px-5 py-4 text-lg font-semibold text-slate-950 disabled:opacity-50 active:scale-[.97]">
              {actionLoading === primaryAction ? `${formatActionLabel(primaryAction)}...` : formatActionLabel(primaryAction)}
            </button>
            {!status?.clocked_in && status?.can_clock_in !== false && categories.length > 0 && !selectedCategoryId && <p className="text-sm text-slate-200">Pick what you're working on</p>}
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 [&>button:last-child:nth-child(odd)]:col-span-full">
              {secondaryActions.map(action => <button key={action} onClick={() => runAction(action)} disabled={!!actionLoading || loading || actionsCooling}
                className="min-h-12 w-full whitespace-normal text-balance max-w-full rounded-control border border-slate-600 px-4 py-3 font-semibold text-slate-100 disabled:opacity-50">
                {actionLoading === action ? `${formatActionLabel(action)}...` : formatActionLabel(action)}
              </button>)}
            </div>
          </ClockActions></div>}

          {employee && error && (
            <p role="alert" className="mt-6 rounded-xl border border-red-500/40 bg-red-500/10 px-4 py-3 text-sm text-red-200">{error}</p>
          )}

          {success && (
            <p className="mt-6 rounded-xl border border-emerald-500/40 bg-emerald-500/10 px-4 py-3 text-sm text-emerald-200">{success}</p>
          )}

          </div>

          {employee && kioskToken && payStubRequestsEnabled && !requestingStub && (
            <button
              type="button"
              onClick={() => { bumpIdleTimer(); setError(null); setSuccess(null); setRequestingStub(true) }}
              disabled={!!actionLoading || loading || actionsCooling}
              className="mt-3 min-h-12 w-full whitespace-normal text-balance max-w-full rounded-control border border-slate-700 px-5 py-3.5 text-sm font-semibold text-slate-200 transition hover:border-cyan-300 hover:bg-cyan-500/10 disabled:cursor-not-allowed disabled:opacity-50"
            >
              Request my pay stub
            </button>
          )}

          <p className="mt-6 rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-3 text-sm text-slate-300">
            After 30 seconds without activity, a 10-second warning appears before your name clears. Sessions end after 5 minutes. Successful actions clear after 8 seconds.
          </p>
        </section>

        {!employee && <section aria-label="Staff PIN" className="min-w-0 order-1 md:order-2 rounded-3xl border border-slate-800 bg-slate-900 p-3 sm:p-6 md:p-8">
          <p className="text-sm font-semibold uppercase tracking-[0.13em] text-cyan-300">Enter PIN</p>
          <div className="mt-4 rounded-2xl border border-slate-700 bg-slate-950 px-2 py-4 whitespace-nowrap text-center text-[clamp(.5rem,5vw,1.875rem)] tracking-[0.2em] text-cyan-200">
            {employee ? 'READY' : maskedPin}
          </div>

          <button
            onClick={handleVerify}
            disabled={loading || !kioskUnlocked || !!employee || pin.length < 4}
            className={`mt-4 min-h-12 w-full whitespace-normal text-balance max-w-full rounded-control px-4 py-3 text-sm font-semibold transition ${
              loading || !kioskUnlocked || employee || pin.length < 4
                ? 'cursor-not-allowed bg-slate-800 text-slate-500'
                : 'bg-cyan-400 text-slate-950 hover:bg-cyan-300'
            }`}
          >
            {loading ? 'Verifying PIN...' : employee ? 'Verified' : 'Verify PIN'}
          </button>

          {error && <p role="alert" className="mt-4 rounded-xl border border-red-500/40 bg-red-500/10 px-4 py-3 text-sm text-red-200">{error}</p>}

          <div className="mt-6 grid grid-cols-3 gap-2 sm:gap-3">
            {keypad.map((key) => (
              <button
                key={key}
                aria-label={key === '⌫' ? 'Delete last digit' : key === 'CLR' ? 'Clear' : key}
                onClick={() => press(key)}
                disabled={loading || !!employee}
                className={`min-h-11 whitespace-normal text-balance max-w-full rounded-control border border-slate-700 bg-slate-950 px-1 py-4 text-lg sm:px-4 font-semibold text-slate-100 transition hover:border-cyan-300 hover:bg-cyan-500/10 ${
                  loading || employee ? 'cursor-not-allowed opacity-50' : ''
                }`}
              >
                {key}
              </button>
            ))}
          </div>
        </section>}
      </div>
      <div>
      <ConfirmDialog open={confirmClockOut} onCancel={() => { setConfirmClockOut(false); setEarlier(false); setStopTime('') }}
        title={earlier ? 'When did you stop working?' : `Clock out at ${clockTime(new Date())}?`}
        description={`Worked ${status ? workedMilliseconds(status) < 60_000 ? 'less than a minute' : formatElapsed(workedMilliseconds(status), 'short') : '—'}. Check that this is when you stopped working.`}
        confirmLabel={earlier ? 'Clock out and send fix' : 'Clock out'} cancelLabel="Keep working"
        confirmDisabled={!!actionLoading || actionsCooling || (earlier && (!status?.clock_in_at || !stoppedAt(status.clock_in_at, stopTime)))}
        details={<div className="space-y-3">
          {!earlier ? <button className="min-h-11 rounded border px-4" onClick={() => setEarlier(true)}>I stopped earlier</button> : <>
            <p>You clocked in on {status?.clock_in_at && new Date(status.clock_in_at).toLocaleString('en-US', { timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit' })}.</p>
            <label className="block">Time you stopped (Guam)<input type="time" value={stopTime} onChange={event => setStopTime(event.target.value)} className="mt-2 min-h-11 w-full rounded border p-3" /></label>
            {stopTime && (!status?.clock_in_at || !stoppedAt(status.clock_in_at, stopTime)) && <p role="alert">Pick a time after clock-in on the clock-in day and before now, within 12 hours of clock-in. For an overnight or longer shift, ask your manager to fix the date and time.</p>}
          </>}
        </div>}
        onConfirm={() => void runAction('clock_out', true)} />
      <ConfirmDialog open={confirmSwitch} onCancel={() => setConfirmSwitch(false)}
        title={`Switch work to ${selectedCategory?.name}?`} confirmLabel="Switch work"
        confirmDisabled={!!actionLoading || loading || actionsCooling}
        onConfirm={() => void runAction('switch_category', true)} />
      <ConfirmDialog
        open={confirmUnlock && !kioskUnlocked}
        onCancel={() => setConfirmUnlock(false)}
        title="Turn on the time clock on this device?"
        description="This turns this phone or tablet into the shared time clock and signs you out here. While it’s on, only the time clock will open. A supervisor can turn it off with their PIN."
        details={<>
          <p className="font-medium text-ink sm:hidden">This is usually for the shared tablet. On your own phone, choose Not now.</p>
          {unlockError && <p role="alert" className="text-danger">{unlockError}</p>}
        </>}
        cancelLabel="Not now"
        confirmLabel="Turn on time clock"
        preferCancel
        busy={unlocking}
        onConfirm={() => void handleUnlock()}
      />
      <ConfirmDialog
        open={confirmLock && kioskUnlocked}
        onCancel={() => { setManagerPin(''); setConfirmLock(false) }}
        title="Turn off the time clock on this device?"
        description={isClerkEnabled
          ? 'Enter a supervisor or manager PIN to return to the staff sign-in page. Staff can use this device to clock in again after a supervisor turns the time clock back on.'
          : 'Staff sign-in is off in local development, so this only clears the current PIN. The time clock stays on.'}
        confirmLabel="Turn off time clock"
        confirmDisabled={isClerkEnabled && !/^\d{4,8}$/.test(managerPin)}
        busy={locking}
        tone="danger"
        onConfirm={() => void handleLock()}
        details={<div>
          <label className="block">Supervisor PIN
            <input type="password" inputMode="numeric" autoComplete="off" maxLength={8} value={managerPin} disabled={locking}
              onChange={e => { setManagerPin(e.target.value.replace(/\D/g, '')); setLockError('') }}
              className="mt-2 min-h-11 w-full rounded border p-3" />
          </label>
          {lockError && <p role="alert" className="mt-3 text-danger">{lockError}</p>}
        </div>}
      />
      </div>
      {idleWarning !== null && <div className="fixed inset-x-3 top-3 z-[calc(var(--z-dialog)+1)] rounded-2xl border border-amber-300 bg-slate-900 p-4 text-center text-lg text-white">
        <p role="status">Still there{employee ? `, ${employee.display_name}` : ''}? Tap I'm still here to keep going<span aria-hidden="true"> ({idleWarning})</span></p>
        <button type="button" onClick={bumpIdleTimer} className="mt-3 min-h-11 whitespace-normal text-balance max-w-full rounded-control bg-cyan-400 px-5 py-3 font-semibold text-slate-950">I'm still here</button>
      </div>}
    </main>
  )
}
