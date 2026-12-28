import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { useSyncExternalStore } from 'react'
import { MemoryRouter, Outlet, Route, Routes, useNavigate } from 'react-router-dom'
import { beforeEach, expect, it, vi } from 'vitest'
import AireKiosk from './AireKiosk'
import { KioskBrowserBoundary } from '../../components/auth/KioskBrowserBoundary'
import ClerkProtectedContent from '../../components/auth/ClerkProtectedContent'

const authMock = vi.hoisted(() => ({ isClerkEnabled: true, isSignedIn: true, isLoaded: true, userRole: 'admin' as 'owner' | 'admin' | 'manager' | 'employee' | null }))
const mocks = vi.hoisted(() => ({ signOut: vi.fn().mockResolvedValue(undefined), lockKiosk: vi.fn(), revokeKioskSession: vi.fn().mockResolvedValue({}), createAdminKioskSession: vi.fn(), getPayrollCutoff: vi.fn(), aireKioskVerify: vi.fn(), aireKioskClockIn: vi.fn(), aireKioskClockOut: vi.fn(), aireKioskStartBreak: vi.fn(), aireKioskSwitchCategory: vi.fn() }))
vi.mock('../../lib/api', () => ({ api: mocks }))
const stubMocks = vi.hoisted(() => ({ choices: vi.fn(), request: vi.fn() }))
vi.mock('../../lib/payStubsApi', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../../lib/payStubsApi')>()
  return { ...actual, kioskPayStubsApi: stubMocks }
})
const authListeners = new Set<() => void>()

function subscribeAuth(listener: () => void) {
  authListeners.add(listener)
  return () => { authListeners.delete(listener) }
}

function changeAuth(isSignedIn: boolean, isLoaded = true) {
  authMock.isSignedIn = isSignedIn
  authMock.isLoaded = isLoaded
  authListeners.forEach(listener => listener())
}

function useMockAuth() {
  const isLoaded = useSyncExternalStore(subscribeAuth, () => authMock.isLoaded)
  const isSignedIn = useSyncExternalStore(subscribeAuth, () => authMock.isSignedIn)
  return { isLoaded, isSignedIn: isLoaded ? isSignedIn : undefined, signOut: mocks.signOut }
}

vi.mock('../../contexts/AuthContext', () => ({
  useAuthContext: () => ({ ...authMock, isSignedIn: useMockAuth().isSignedIn === true, isStaff: true }),
}))
const fixtureClerk = { get loaded() { return authMock.isLoaded }, signOut: mocks.signOut }
vi.mock('@clerk/clerk-react', () => ({
  useAuth: useMockAuth,
  useClerk: () => { useMockAuth(); return fixtureClerk },
  useUser: () => ({}),
  RedirectToSignIn: () => <h1>Staff sign in</h1>,
  SignInButton: ({ children }: { children: React.ReactNode }) => children,
}))
vi.mock('../../components/time-tracking/PayrollCutoffNotice', () => ({ default: ({ kiosk }: { kiosk: { notice: unknown } }) => <div data-testid="warning">{kiosk.notice ? 'notice' : 'none'}</div> }))

const employee = { id: 1, display_name: 'Avery', full_name: 'Avery Fixture' }
const exitButton = 'Turn off time clock on this device'
const category = { id: 1, name: 'Ground operations' }
const idle = { clocked_in: false, can_clock_in: true, time_category: null }
const working = { clocked_in: true, status: 'clocked_in', time_category: category }

beforeEach(() => {
  vi.clearAllMocks()
  mocks.lockKiosk.mockResolvedValue({ status: 204 })
  localStorage.clear()
  changeAuth(true)
  mocks.signOut.mockReset().mockResolvedValue(undefined)
  mocks.revokeKioskSession.mockReset().mockResolvedValue({ status: 204 })
  authMock.userRole = 'admin'
  sessionStorage.setItem('aire_kiosk_access_session', JSON.stringify({ token: 'access', expiresAt: '2099-01-01T00:00:00Z', unlockedBy: 'QA' }))
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'employee-token', current_status: idle, available_categories: [category] } })
  mocks.aireKioskClockIn.mockResolvedValue({ data: { employee, current_status: working, available_categories: [category], time_entry: { time_category: category } } })
  mocks.aireKioskClockOut.mockResolvedValue({ data: { employee, current_status: idle, available_categories: [category], time_entry: { time_category: category } } })
})

it('does not wait for warning reads to finish clocking and ignores reads superseded by actions or reset', async () => {
  const pending: Array<(response: { data: unknown }) => void> = []
  mocks.getPayrollCutoff.mockImplementation(() => new Promise(resolve => pending.push(resolve)))
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  for (const digit of '1234') fireEvent.click(screen.getByRole('button', { name: digit }))
  fireEvent.click(screen.getByRole('button', { name: 'Verify PIN' }))
  const clockIn = await screen.findByRole('button', { name: 'Clock in' })
  await waitFor(() => expect(clockIn).toBeEnabled())
  expect(mocks.getPayrollCutoff).toHaveBeenCalledWith('access', 'employee-token')
  fireEvent.click(clockIn)
  await screen.findByText('Avery clocked in for Ground operations.')
  await act(async () => { pending[0]({ data: { cutoff: {}, acknowledged: false } }) })
  expect(screen.getByTestId('warning')).toHaveTextContent('none')
  await waitFor(() => expect(screen.getByRole('button', { name: 'Clock out' })).toBeEnabled(), { timeout: 2500 })
  fireEvent.click(screen.getByRole('button', { name: 'Clock out' }))
  await screen.findByText(/Avery clocked out — .* (today|this shift)/)
  expect(mocks.aireKioskClockIn).toHaveBeenCalledOnce()
  expect(mocks.aireKioskClockOut).toHaveBeenCalledOnce()
  fireEvent.click(screen.getByRole('button', { name: 'Not you? Reset' }))
  await act(async () => { for (const resolve of pending.slice(1)) resolve({ data: { cutoff: {}, acknowledged: false } }) })
  expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
  expect(screen.getByTestId('warning')).toHaveTextContent('none')
})

// Preserve the existing shared-device access gates alongside the warning race test.
it('shows the admin sign-in prompt when signed out', () => {
  sessionStorage.clear()
  authMock.isSignedIn = false
  authMock.userRole = null
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByRole('button', { name: 'Manager or admin sign in' })).toBeInTheDocument()
})

it('shows an admin-only message for signed-in non-admin users', () => {
  sessionStorage.clear()
  changeAuth(true)
  mocks.signOut.mockReset().mockResolvedValue(undefined)
  mocks.revokeKioskSession.mockReset().mockResolvedValue({ status: 204 })
  authMock.userRole = 'employee'
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByText(/only managers and admins can open this kiosk/i)).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Manager or admin sign in' })).not.toBeInTheDocument()
})

it('lets a signed-in manager unlock the kiosk', () => {
  sessionStorage.clear()
  changeAuth(true)
  mocks.signOut.mockReset().mockResolvedValue(undefined)
  mocks.revokeKioskSession.mockReset().mockResolvedValue({ status: 204 })
  authMock.userRole = 'manager'
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.queryByText(/only managers and admins can open this kiosk/i)).not.toBeInTheDocument()
  expect(screen.getAllByRole('button', { name: /unlock/i }).length).toBeGreaterThan(0)
})

it('hides pay stub requests while they are off in Settings', async () => {
  mocks.getPayrollCutoff.mockResolvedValue({ data: null })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  for (const digit of '1234') fireEvent.click(screen.getByRole('button', { name: digit }))
  fireEvent.click(screen.getByRole('button', { name: 'Verify PIN' }))
  expect(await screen.findByRole('button', { name: 'Clock in' })).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Request my pay stub' })).not.toBeInTheDocument()
})

it('lets a verified employee request a pay stub and confirms it went to the office', async () => {
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'employee-token', current_status: idle, available_categories: [category], pay_stub_requests_enabled: true } })
  mocks.getPayrollCutoff.mockResolvedValue({ data: null })
  stubMocks.choices.mockResolvedValue({ pay_dates: [], years: [2026], pay_dates_available: true, on_file_email_hint: 'a•••@example.com' })
  stubMocks.request.mockResolvedValue({ message: 'Your request was sent to the office.' })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.queryByRole('button', { name: 'Request my pay stub' })).not.toBeInTheDocument()
  for (const digit of '1234') fireEvent.click(screen.getByRole('button', { name: digit }))
  fireEvent.click(screen.getByRole('button', { name: 'Verify PIN' }))
  fireEvent.click(await screen.findByRole('button', { name: 'Request my pay stub' }))
  expect(screen.queryByRole('button', { name: 'Clock in' })).not.toBeInTheDocument()
  fireEvent.click(await screen.findByRole('button', { name: 'Send request to the office' }))
  expect(await screen.findByText('Your request was sent to the office.')).toBeInTheDocument()
  expect(stubMocks.request).toHaveBeenCalledWith('access', 'employee-token', { scope: 'latest', statementId: undefined, year: undefined })
  expect(screen.getByRole('button', { name: 'Clock in' })).toBeInTheDocument()
})

it('says a manager or admin unlocks it, and offers the way out only while locked', () => {
  sessionStorage.clear()
  changeAuth(true)
  mocks.signOut.mockReset().mockResolvedValue(undefined)
  mocks.revokeKioskSession.mockReset().mockResolvedValue({ status: 204 })
  authMock.userRole = 'manager'
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByText('A manager or admin unlocks this kiosk before staff can enter a PIN.')).toBeInTheDocument()
  expect(screen.queryByRole('link', { name: 'Admin' })).not.toBeInTheDocument()
  expect(screen.queryByRole('link', { name: 'Home' })).not.toBeInTheDocument()
})

it('hides the Admin and Home links on the shared device while unlocked', () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByRole('button', { name: exitButton })).toBeInTheDocument()
  expect(screen.queryByRole('link', { name: 'Admin' })).not.toBeInTheDocument()
  expect(screen.queryByRole('link', { name: 'Home' })).not.toBeInTheDocument()
  expect(screen.getByRole('button', { name: exitButton })).toBeInTheDocument()
})

async function verifyEmployee() {
  for (const digit of '1234') fireEvent.click(screen.getByRole('button', { name: digit }))
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Verify PIN' })) })
}

it('puts PIN first on phones and gates actions behind verification', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByRole('region', { name: 'Staff PIN' })).toHaveClass('order-1')
  expect(screen.queryByRole('button', { name: 'Clock in' })).not.toBeInTheDocument()
  await verifyEmployee()
  expect(screen.getByRole('button', { name: 'Clock in' })).toBeEnabled()
  expect(screen.queryByRole('button', { name: 'Clock out' })).not.toBeInTheDocument()
})

it('preserves lockout copy', async () => {
  mocks.aireKioskVerify.mockResolvedValue({ error: 'Too many failed PIN attempts. Try again in 15 minutes.', status: 429 })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  expect(screen.getByText('Too many failed PIN attempts. Try again in 15 minutes.')).toBeInTheDocument()
})

it('clears the employee after 30 seconds idle', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    expect(screen.getByText('Avery Fixture')).toBeInTheDocument()
    await act(async () => { vi.advanceTimersByTime(30_000) })
    expect(screen.getByRole('status')).toHaveTextContent('Still there, Avery?')
    for (let i = 0; i < 10; i++) await act(async () => { vi.advanceTimersByTime(1000) })
    expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
  } finally { vi.useRealTimers() }
})

it('keeps state until server success and on refusal', async () => {
  let resolve!: (value: unknown) => void
  mocks.aireKioskClockIn.mockImplementation(() => new Promise(r => { resolve = r }))
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  fireEvent.click(screen.getByRole('button', { name: 'Clock in' }))
  expect(screen.getByText('Off the clock')).toBeInTheDocument()
  await act(async () => { resolve({ error: 'Not allowed', status: 422 }) })
  expect(screen.getByText('Off the clock')).toBeInTheDocument()
})

it.each([undefined, 500])('re-reads unknown outcome %s before another punch', async status => {
  let resolve!: (value: unknown) => void
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskVerify.mockImplementation(() => new Promise(r => { resolve = r }))
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Response lost', status })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByRole('button', { name: 'Clock in...' })).toBeDisabled()
  expect(mocks.aireKioskVerify).toHaveBeenLastCalledWith('1234', 'access')
  await act(async () => { resolve({ data: { employee, kiosk_token: 'refreshed', current_status: working, available_categories: [category] } }) })
  await waitFor(() => expect(screen.getByRole('button', { name: 'Clock out' })).toBeEnabled(), { timeout: 2500 })
})


it('renders the verified primary action before the supervisor controls', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  const action = screen.getByRole('button', { name: 'Clock in' })
  const lock = screen.getByRole('button', { name: exitButton })
  expect(lock.compareDocumentPosition(action) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  expect(action.parentElement).toHaveClass('fixed', 'bottom-0')
  expect(screen.getByRole('heading', { name: 'AIRE kiosk' })).toBeInTheDocument()
  expect(screen.getByText(/Guam ·/)).toBeInTheDocument()
})

it('keeps one-category clock-in enabled when an uncertain punch re-reads idle', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Server error', status: 500 })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(mocks.aireKioskVerify).toHaveBeenCalledTimes(2)
  expect(screen.getByRole('button', { name: 'Clock in' })).toBeEnabled()
})

it('keeps a still-available multi-category selection after a refusal and refreshes stale status', async () => {
  const second = { id: 2, name: 'Flight Instruction' }
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: idle, available_categories: [category, second] } })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  fireEvent.click(screen.getByRole('radio', { name: 'Flight Instruction' }))
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Already changed', status: 422 })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(mocks.aireKioskVerify).toHaveBeenCalledTimes(2)
  expect(screen.getByRole('radio', { name: 'Flight Instruction' })).toBeChecked()
})

it('pauses primary and break actions for 1.5 seconds after a successful punch', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeDisabled()
    expect(screen.getByRole('button', { name: 'Start break' })).toBeDisabled()
    fireEvent.click(screen.getByRole('button', { name: 'Clock out' }))
    expect(mocks.aireKioskClockOut).not.toHaveBeenCalled()
    await act(async () => { vi.advanceTimersByTime(1499) })
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeDisabled()
    await act(async () => { vi.advanceTimersByTime(1) })
    expect(screen.getByRole('button', { name: 'Clock out' })).toBeEnabled()
    expect(screen.getByRole('button', { name: 'Start break' })).toBeEnabled()
  } finally { vi.useRealTimers() }
})

it.each([0.5, 1, 12, 13])('uses employee Clock confirmation thresholds at %s hours', async hours => {
  vi.useFakeTimers()
  const now = new Date('2026-11-14T03:00:00Z')
  vi.setSystemTime(now)
  try {
    mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: { ...working, break_minutes: 0, clock_in_at: new Date(+now - hours * 3600000).toISOString() }, available_categories: [category] } })
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock out' })) })
    if (hours < 1 || hours > 12) {
      expect(screen.getByRole('alertdialog', { name: 'Clock out at 1:00 PM?' })).toBeInTheDocument()
      expect(screen.getByText(/Check that this is when you stopped working/)).toBeInTheDocument()
      expect(mocks.aireKioskClockOut).not.toHaveBeenCalled()
      await act(async () => { fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Clock out' })) })
    }
    expect(mocks.aireKioskClockOut).toHaveBeenCalledOnce()
  } finally { vi.useRealTimers() }
})

it('clears the session if a reconciliation identifies another employee', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Lost', status: 500 })
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee: { ...employee, id: 2 }, current_status: idle, available_categories: [category] } })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
  expect(screen.queryByText('Avery Fixture')).not.toBeInTheDocument()
})

it('removes the supervisor unlock when reconciliation says the kiosk is locked', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Lost', status: 500 })
  mocks.aireKioskVerify.mockResolvedValue({ code: 'kiosk_device_revoked', error: 'Kiosk is locked. Ask an admin to unlock it before use.' })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  await waitFor(() => expect(sessionStorage.getItem('aire_kiosk_access_session')).toBeNull())
  expect(screen.getByText('Kiosk locked')).toBeInTheDocument()
})

it('announces a saved punch discovered during reconciliation', async () => {
  const listener = vi.fn()
  window.addEventListener('aire:clock-action', listener)
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    mocks.aireKioskClockIn.mockResolvedValue({ error: 'Lost', status: 500 })
    mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: working, available_categories: [category] } })
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
    expect(listener).toHaveBeenCalledOnce()
    expect(screen.getByText('On the clock')).toBeInTheDocument()
  } finally { window.removeEventListener('aire:clock-action', listener) }
})

it.each(['lock', 'expiry'])('ignores verification finishing after %s', async reason => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    let resolve!: (value: unknown) => void
    mocks.aireKioskVerify.mockImplementation(() => new Promise(r => { resolve = r }))
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    if (reason === 'lock') {
      fireEvent.click(screen.getByRole('button', { name: exitButton }))
      await act(async () => { fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } }); fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' })) })
    }
    else vi.setSystemTime(new Date('2100-01-01T00:00:00Z'))
    await act(async () => { resolve({ data: { employee, kiosk_token: 'token', current_status: idle, available_categories: [category] } }) })
    expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Clock in' })).not.toBeInTheDocument()
    expect(sessionStorage.getItem('aire_kiosk_access_session')).toBeNull()
  } finally { vi.useRealTimers() }
})

it('shows the work type when chips are hidden for a single category', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  expect(screen.getByText('Working on: Ground operations')).toBeInTheDocument()
  expect(screen.queryByRole('radio')).not.toBeInTheDocument()
})

it('corrects stale clock state after a refused punch', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Already clocked in', status: 422 })
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'refreshed', current_status: working, available_categories: [category] } })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByText('On the clock')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Clock out' })).toBeInTheDocument()
})

it('empty-space taps in a confirmation do not extend the warning', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: { ...working, clock_in_at: '2026-11-14T02:30:00Z' }, available_categories: [category] } })
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    fireEvent.click(screen.getByRole('button', { name: 'Clock out' }))
    await act(async () => { vi.advanceTimersByTime(30000) })
    const warning = screen.getByRole('status')
    expect(warning).toHaveTextContent("Still there, Avery? Tap I'm still here to keep going")
    expect(warning.parentElement).toHaveClass('z-[calc(var(--z-dialog)+1)]')
    expect(warning.querySelector('[aria-hidden=true]')).toHaveTextContent('(10)')
    fireEvent.pointerDown(screen.getByRole('main'))
    fireEvent.click(screen.getByRole('alertdialog'))
    fireEvent.keyDown(screen.getByRole('alertdialog'), { key: 'Tab' })
    await act(async () => { vi.advanceTimersByTime(10000) })
    expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
    expect(screen.queryByRole('status')).not.toBeInTheDocument()
  } finally { vi.useRealTimers() }
})

it('shows Guam time when the device uses America/Los_Angeles', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  vi.stubEnv('TZ', 'America/Los_Angeles')
  // Node worker threads cannot reliably change their native default zone at
  // runtime. Model the device locale call too; an implicit-zone header fails.
  const localeTime = Date.prototype.toLocaleTimeString
  const spy = vi.spyOn(Date.prototype, 'toLocaleTimeString').mockImplementation(function(this: Date, locales, options) {
    return localeTime.call(this, locales, { ...options, timeZone: options?.timeZone ?? 'America/Los_Angeles' })
  })
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    expect(screen.getByText('Guam · 1:00 PM')).toBeInTheDocument()
    expect(screen.queryByText('Guam · 7:00 PM')).not.toBeInTheDocument()
  } finally { spy.mockRestore(); vi.unstubAllEnvs(); vi.useRealTimers() }
})

it.each(['Invalid PIN', 'Kiosk access is temporarily locked. Please contact a manager.'])('places %s beside the PIN controls', async message => {
  mocks.aireKioskVerify.mockResolvedValue({ error: message, status: 422 })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  const pinSection = screen.getByRole('region', { name: 'Staff PIN' })
  expect(pinSection).toContainElement(screen.getByRole('alert'))
  expect(screen.getByRole('alert')).toHaveTextContent(message === 'Invalid PIN' ? "That PIN didn't match. Try again." : message)
  expect(screen.getByRole('button', { name: 'Verify PIN' }).compareDocumentPosition(screen.getByRole('alert')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
})

it('keeps punch errors beside the employee actions', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  mocks.aireKioskClockIn.mockResolvedValue({ error: 'Punch refused', status: 422 })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByRole('alert')).toHaveTextContent('Punch refused')
  expect(screen.getByRole('button', { name: 'Clock in' }).closest('section')).toContainElement(screen.getByRole('alert'))
})


it('uses saved work only while still assigned and explains a missing choice', async () => {
  localStorage.setItem('aire-last-work-1', '2')
  const second = { id: 2, name: 'Flight Instruction' }
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: idle, available_categories: [category, second] } })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  expect(screen.getByRole('radio', { name: second.name })).toBeChecked()
  fireEvent.click(screen.getByRole('button', { name: 'Not you? Reset' }))
  localStorage.setItem('aire-last-work-1', '99')
  await verifyEmployee()
  expect(screen.getByRole('button', { name: 'Clock in' })).toBeDisabled()
  expect(screen.getByText("Pick what you're working on")).toBeInTheDocument()
})

it('clears a wrong PIN and provides keypad names and a main landmark', async () => {
  mocks.aireKioskVerify.mockResolvedValue({ error: 'Invalid PIN' })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.getByRole('main')).toBeInTheDocument()
  expect(screen.queryByText('Off the clock')).not.toBeInTheDocument()
  expect(screen.getByText('——————')).toHaveClass('whitespace-nowrap')
  expect(screen.getByRole('button', { name: 'Delete last digit' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Clear' })).toBeInTheDocument()
  await verifyEmployee()
  expect(screen.getByText("That PIN didn't match. Try again.")).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Verify PIN' })).toBeDisabled()
})

it('requires confirmation to lock and provides a 44px supervisor target', async () => {
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  expect(screen.queryByRole('button', { name: 'Turn off time clock' })).not.toBeInTheDocument()
  const supervisor = screen.getByRole('button', { name: exitButton })
  expect(supervisor).toHaveClass('min-h-11')
  fireEvent.click(supervisor)
  expect(screen.getByText(/enter a supervisor or manager PIN to return to the staff sign-in page/i)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
  expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
  fireEvent.click(supervisor)
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } }); fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' }))
  await waitFor(() => expect(sessionStorage.getItem('aire_kiosk_access_session')).toBeNull())
})

it('warns during a pay stub draft and keeps it when typing resumes', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: idle, available_categories: [category], pay_stub_requests_enabled: true } })
    stubMocks.choices.mockResolvedValue({ pay_dates: [], years: [2026], pay_dates_available: true })
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Request my pay stub' })) })
    await act(async () => { vi.advanceTimersByTime(30000) })
    expect(screen.getByRole('status')).toHaveTextContent('Still there, Avery?')
    fireEvent.change(screen.getAllByRole('textbox')[0], { target: { value: 'avery@example.com' } })
    await act(async () => { vi.advanceTimersByTime(10000) })
    expect(screen.queryByRole('status')).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Send request to the office' })).toBeInTheDocument()
  } finally { vi.useRealTimers() }
})

it('selecting different work waits for Switch work and confirmation', async () => {
  const second = { id: 2, name: 'Flight Instruction' }
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: working, available_categories: [category, second] } })
  mocks.aireKioskSwitchCategory.mockResolvedValue({ data: { employee, current_status: { ...working, time_category: second }, available_categories: [category, second], time_entry: { time_category: second } } })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  fireEvent.click(screen.getByRole('radio', { name: second.name }))
  expect(mocks.aireKioskSwitchCategory).not.toHaveBeenCalled()
  expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Switch work' }))
  expect(screen.getByRole('alertdialog', { name: 'Switch work to Flight Instruction?' })).toBeInTheDocument()
  expect(mocks.aireKioskSwitchCategory).not.toHaveBeenCalled()
  await act(async () => { fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Switch work' })) })
  expect(mocks.aireKioskSwitchCategory).toHaveBeenCalledWith('access', 'token', 2)
  expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
})


it('does not warn on an empty lobby, after clearing digits, or after reset', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await act(async () => { vi.advanceTimersByTime(300000) })
    expect(screen.queryByRole('status')).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: '1' }))
    await act(async () => { vi.advanceTimersByTime(30000) })
    expect(screen.getByRole('status')).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Clear' }))
    await act(async () => { vi.advanceTimersByTime(60000) })
    expect(screen.queryByRole('status')).not.toBeInTheDocument()
    await verifyEmployee()
    fireEvent.click(screen.getByRole('button', { name: 'Not you? Reset' }))
    await act(async () => { vi.advanceTimersByTime(60000) })
    expect(screen.queryByRole('status')).not.toBeInTheDocument()
  } finally { vi.useRealTimers() }
})

it('explicitly renews idle time but never extends the five-minute PIN deadline', async () => {
  vi.useFakeTimers()
  vi.setSystemTime(new Date('2026-11-14T03:00:00Z'))
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    await verifyEmployee()
    for (let i = 0; i < 9; i++) {
      await act(async () => { vi.advanceTimersByTime(30000) })
      expect(screen.getByRole('status')).toBeInTheDocument()
      fireEvent.click(screen.getByRole('button', { name: "I'm still here" }))
      expect(screen.queryByRole('status')).not.toBeInTheDocument()
    }
    // At 4:50 the hard-cap warning appears even though idle time was renewed at 4:30.
    await act(async () => { vi.advanceTimersByTime(20000) })
    expect(screen.getByRole('status')).toHaveTextContent('(10)')
    fireEvent.click(screen.getByRole('button', { name: "I'm still here" }))
    expect(screen.getByRole('status')).toBeInTheDocument()
    await act(async () => { vi.advanceTimersByTime(10000) })
    expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
    expect(screen.queryByText('Avery Fixture')).not.toBeInTheDocument()
  } finally { vi.useRealTimers() }
})

it.each([[[]], [[category]]])('does not suggest picking work when clock-in is unavailable (%j)', async assigned => {
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: { ...idle, can_clock_in: false }, available_categories: assigned } })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  expect(screen.queryByText("Pick what you're working on")).not.toBeInTheDocument()
})

it('disables Switch work confirmation and controls while switching, then cools actions', async () => {
  const second = { id: 2, name: 'Flight Instruction' }
  mocks.aireKioskVerify.mockResolvedValue({ data: { employee, kiosk_token: 'token', current_status: working, available_categories: [category, second] } })
  let resolve!: (result: unknown) => void
  mocks.aireKioskSwitchCategory.mockImplementation(() => new Promise(r => { resolve = r }))
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  fireEvent.click(screen.getByRole('radio', { name: second.name }))
  fireEvent.click(screen.getByRole('button', { name: 'Switch work' }))
  fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Switch work' }))
  expect(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Switch work' })).toBeDisabled()
  await act(async () => { resolve({ data: { employee, current_status: { ...working, time_category: second }, available_categories: [category, second], time_entry: { time_category: second } } }) })
  expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Clock out' })).toBeDisabled()
})

it('leaves the supervisor signed in and stores nothing when they cancel setup', () => {
  sessionStorage.clear()
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  fireEvent.click(screen.getByRole('button', { name: 'Unlock kiosk' }))
  const dialog = screen.getByRole('alertdialog', { name: 'Turn on the time clock on this device?' })
  const cancel = within(dialog).getByRole('button', { name: 'Not now' })
  expect(cancel).toHaveFocus()
  expect(mocks.createAdminKioskSession).not.toHaveBeenCalled()
  fireEvent.click(cancel)
  expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Unlock kiosk' })).toBeEnabled()
  expect(mocks.createAdminKioskSession).not.toHaveBeenCalled()
  expect(mocks.signOut).not.toHaveBeenCalled()
  expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
  expect(sessionStorage.getItem('aire_kiosk_access_session')).toBeNull()
})

it('signs the manager out after unlocking and exposes no workspace links', async () => {
  sessionStorage.clear()
  mocks.signOut.mockImplementation(async () => changeAuth(false))
  mocks.createAdminKioskSession.mockResolvedValue({ data: { kiosk_access_token: 'new-device', expires_at: '2099-01-01T00:00:00Z', unlocked_by: { full_name: 'Roke' } } })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  fireEvent.click(screen.getByRole('button', { name: 'Unlock kiosk' }))
  expect(mocks.createAdminKioskSession).not.toHaveBeenCalled()
  fireEvent.click(screen.getByRole('button', { name: 'Turn on time clock' }))
  await waitFor(() => expect(authMock.isSignedIn).toBe(false))
  expect(mocks.createAdminKioskSession).toHaveBeenCalledTimes(1)
  expect(JSON.parse(localStorage.getItem('aire_kiosk_access_session')!).token).toBe('new-device')
  expect(screen.queryByRole('link')).not.toBeInTheDocument()
 })

function FixtureNavigation() {
  const navigate = useNavigate()
  return <>
    <button onClick={() => navigate('/admin')}>Open staff route</button>
    <button onClick={() => navigate('/')}>Open public route</button>
  </>
}

function openKioskWithStaffSignIn(path = '/kiosk') {
  return render(<MemoryRouter initialEntries={[path]}>
    <FixtureNavigation />
    <Routes>
      <Route element={<KioskBrowserBoundary><Outlet /></KioskBrowserBoundary>}>
        <Route path="/" element={<h1>Public site</h1>} />
        <Route path="/kiosk" element={<AireKiosk />} />
        <Route path="/admin" element={<ClerkProtectedContent requiredRole="staff"><h1>Staff workspace</h1></ClerkProtectedContent>} />
      </Route>
    </Routes>
  </MemoryRouter>)
}

function deferred<T>() {
  let finish!: (value: T) => void
  let fail!: (reason: Error) => void
  const promise = new Promise<T>((resolve, reject) => { finish = resolve; fail = reject })
  return { promise, finish, fail }
}

function holdClerkSignOut() {
  const operation = deferred<void>()
  // The current Clerk SDK supports a callback in place of its default redirect.
  // Keep auth signed in until Clerk emits the completed state.
  mocks.signOut.mockImplementation(async (callback?: () => void) => {
    await operation.promise
    if (typeof callback === 'function') callback()
  })
  return operation
}

function useSharedDeviceSession() {
  localStorage.setItem('aire_kiosk_access_session', sessionStorage.getItem('aire_kiosk_access_session')!)
  sessionStorage.clear()
}

const finishing = () => screen.getByRole('heading', { name: 'Finishing sign-out' })
const staffRoute = () => fireEvent.click(screen.getByRole('button', { name: 'Open staff route' }))
const workspace = () => screen.queryByRole('heading', { name: 'Staff workspace' })
const signIn = () => screen.queryByRole('heading', { name: 'Staff sign in' })
const tick = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms) })

it('opens the staff workspace normally on a device that was never a kiosk', () => {
  sessionStorage.clear()
  openKioskWithStaffSignIn('/admin')
  expect(workspace()).toBeVisible()
  expect(mocks.signOut).not.toHaveBeenCalled()
})

it.each([
  { status: 204 },
  { code: 'kiosk_device_revoked', error: 'Kiosk session expired', status: 401 },
])('returns to normal staff sign-in after a supervisor PIN is submitted ($status)', async result => {
  authMock.isSignedIn = false
  authMock.userRole = null
  const saved = sessionStorage.getItem('aire_kiosk_access_session')!
  localStorage.setItem('aire_kiosk_access_session', saved)
  mocks.lockKiosk.mockResolvedValue(result)
  openKioskWithStaffSignIn()
  fireEvent.click(screen.getByRole('button', { name: exitButton }))
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } })
  fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' }))
  await screen.findByRole('heading', { name: 'Staff sign in' })
  expect(mocks.lockKiosk).toHaveBeenCalledWith('access', '864200')
  expect(sessionStorage.getItem('aire_kiosk_access_session')).toBeNull()
  expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
})

it('continues an existing device session without creating one again', async () => {
  authMock.isSignedIn = false
  authMock.userRole = null
  const saved = sessionStorage.getItem('aire_kiosk_access_session')!
  sessionStorage.clear()
  localStorage.setItem('aire_kiosk_access_session', saved)
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  expect(mocks.aireKioskVerify).toHaveBeenCalledWith('1234', 'access')
  expect(screen.getByText('Avery Fixture')).toBeVisible()
  expect(screen.getByText(/this device only opens the shared time clock/i)).toBeVisible()
  expect(mocks.createAdminKioskSession).not.toHaveBeenCalled()
  expect(mocks.signOut).not.toHaveBeenCalled()
  expect(localStorage.getItem('aire_kiosk_access_session')).toBe(saved)
})


it.each([403, 422])('refuses a worker or wrong PIN and keeps the kiosk active (%i)', async status => {
  mocks.lockKiosk.mockResolvedValue({ error: 'Invalid PIN', status })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  fireEvent.click(screen.getByRole('button', { name: exitButton }))
  const dialog = screen.getByRole('alertdialog')
  expect(within(dialog).getByRole('button', { name: 'Turn off time clock' })).toBeDisabled()
  fireEvent.click(within(dialog).getByRole('button', { name: 'Turn off time clock' }))
  expect(mocks.lockKiosk).not.toHaveBeenCalled()
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '0000' } })
  await act(async () => { fireEvent.click(within(dialog).getByRole('button', { name: 'Turn off time clock' })) })
  expect(within(dialog).getByRole('alert')).toHaveTextContent('Enter a supervisor or manager PIN and try again.')
  expect(screen.getByLabelText('Supervisor PIN')).toHaveValue('')
  expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
  expect(screen.getByRole('button', { name: exitButton })).toBeInTheDocument()
})

it('keeps the kiosk active when offline and allows retry', async () => {
  changeAuth(false)
  mocks.lockKiosk.mockResolvedValueOnce({ error: 'Failed to fetch' })
  openKioskWithStaffSignIn()
  fireEvent.click(screen.getByRole('button', { name: exitButton }))
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } })
  fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' }))
  expect(await screen.findByRole('alert')).toHaveTextContent('Check your internet connection, then try again.')
  expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
  expect(screen.queryByRole('heading', { name: 'Staff sign in' })).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' }))
  await screen.findByRole('heading', { name: 'Staff sign in' })
})

it('keeps setup open when offline without signing out or storing a session', async () => {
  sessionStorage.clear()
  mocks.createAdminKioskSession.mockResolvedValueOnce({ error: 'Failed to fetch' })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  fireEvent.click(screen.getByRole('button', { name: 'Unlock kiosk' }))
  fireEvent.click(screen.getByRole('button', { name: 'Turn on time clock' }))
  const dialog = screen.getByRole('alertdialog')
  expect(await within(dialog).findByRole('alert')).toHaveTextContent('Check your internet connection, then try again.')
  expect(within(dialog).getByRole('button', { name: 'Not now' })).toBeEnabled()
  expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
  expect(mocks.signOut).not.toHaveBeenCalled()
})

it('clears revoked device access and explains that a refused clock-in was not saved', async () => {
  authMock.isSignedIn = false
  authMock.userRole = null
  mocks.aireKioskClockIn.mockResolvedValue({ code: 'kiosk_device_revoked', error: 'Kiosk is locked. Ask an admin to unlock it before use.', status: 422 })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByRole('alert')).toHaveTextContent("This kiosk was locked by an admin. Your clock-in wasn't saved.")
  expect(screen.queryByRole('button', { name: exitButton })).not.toBeInTheDocument()
  expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
})

it.each([
  { status: 422, code: 'kiosk_employee_session_refused', error: 'Kiosk session expired. Please enter your PIN again.' },
  { status: 401, code: 'kiosk_employee_session_refused', error: 'Kiosk access is unavailable for this employee.' },
])('ends only the employee session on $error', async result => {
  mocks.aireKioskClockIn.mockResolvedValue(result)
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  await verifyEmployee()
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Clock in' })) })
  expect(screen.getByText('Waiting for PIN')).toBeInTheDocument()
  expect(screen.getByRole('alert')).toHaveTextContent('Please enter your PIN again.')
  expect(screen.getByRole('button', { name: exitButton })).toBeInTheDocument()
  expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
})

it('shows the manager PIN lockout message', async () => {
  const error = 'Your PIN is locked for now. Ask a manager to reset it, or try again after 4:00 PM.'
  mocks.lockKiosk.mockResolvedValue({ error, status: 422 })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  fireEvent.click(screen.getByRole('button', { name: exitButton }))
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } })
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' })) })
  expect(within(screen.getByRole('alertdialog')).getByRole('alert')).toHaveTextContent(error)
})

function submitSupervisorPin() {
  fireEvent.click(screen.getByRole('button', { name: exitButton }))
  fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '864200' } })
  fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' }))
}

it('says to wait when there were too many PIN tries', async () => {
  mocks.lockKiosk.mockResolvedValue({ error: 'Rate limit exceeded. Please try again later.', status: 429 })
  render(<MemoryRouter><AireKiosk /></MemoryRouter>)
  submitSupervisorPin()
  const message = await within(screen.getByRole('alertdialog')).findByRole('alert')
  expect(message).toHaveTextContent('Too many PIN tries. Wait 5 minutes, then try again.')
  expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
})

it('lets the supervisor try again when turning the clock off never answers', async () => {
  vi.useFakeTimers()
  try {
    mocks.lockKiosk.mockImplementationOnce(() => new Promise(() => undefined))
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    submitSupervisorPin()
    const dialog = screen.getByRole('alertdialog')
    expect(within(dialog).getByRole('button', { name: 'Cancel' })).toBeDisabled()
    await act(async () => { await vi.advanceTimersByTimeAsync(20_000) })
    expect(within(dialog).getByRole('alert')).toHaveTextContent('Check your internet connection, then try again.')
    expect(within(dialog).getByRole('button', { name: 'Cancel' })).toBeEnabled()
    expect(within(dialog).getByRole('button', { name: 'Turn off time clock' })).toBeEnabled()
    expect(sessionStorage.getItem('aire_kiosk_access_session')).not.toBeNull()
  } finally { vi.useRealTimers() }
})

it('turns off a clock the server starts after setup stopped waiting', async () => {
  vi.useFakeTimers()
  try {
    sessionStorage.clear()
    let answer!: (result: unknown) => void
    mocks.createAdminKioskSession.mockImplementationOnce(() => new Promise(resolve => { answer = resolve }))
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    fireEvent.click(screen.getByRole('button', { name: 'Unlock kiosk' }))
    fireEvent.click(screen.getByRole('button', { name: 'Turn on time clock' }))
    await act(async () => { await vi.advanceTimersByTimeAsync(20_000) })
    const dialog = screen.getByRole('alertdialog')
    expect(within(dialog).getByRole('alert')).toHaveTextContent('Check your internet connection, then try again.')
    expect(within(dialog).getByRole('button', { name: 'Not now' })).toBeEnabled()
    await act(async () => { answer({ data: { kiosk_access_token: 'late', expires_at: '2099-01-01T00:00:00Z', unlocked_by: { full_name: 'Roke' } } }) })
    expect(mocks.revokeKioskSession).toHaveBeenCalledWith('late')
    expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
    expect(mocks.signOut).not.toHaveBeenCalled()
  } finally { vi.useRealTimers() }
})

it('holds the staff route during slow sign-out and until Clerk reports signed out', async () => {
  useSharedDeviceSession()
  const operation = holdClerkSignOut()
  const first = openKioskWithStaffSignIn()
  submitSupervisorPin()
  await act(async () => undefined)
  staffRoute()
  expect(workspace()).not.toBeInTheDocument()
  expect(finishing()).toBeVisible()
  first.unmount()
  openKioskWithStaffSignIn('/admin')
  expect(finishing()).toBeVisible()
  await act(async () => operation.finish())
  expect(finishing()).toBeVisible()
  expect(signIn()).not.toBeInTheDocument()
  await act(async () => changeAuth(false))
  expect(signIn()).toBeVisible()
})

it('holds across retry and reload after failed sign-out, and retries on reconnect', async () => {
  useSharedDeviceSession()
  mocks.signOut.mockRejectedValue(new Error('Provider unavailable'))
  const first = openKioskWithStaffSignIn()
  submitSupervisorPin()
  await act(async () => undefined)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Retry sign-out' })).toBeEnabled())
  first.unmount()
  openKioskWithStaffSignIn('/admin')
  expect(workspace()).not.toBeInTheDocument()
  expect(finishing()).toBeVisible()
  await waitFor(() => expect(screen.getByRole('button', { name: 'Retry sign-out' })).toBeEnabled())
  const attempts = mocks.signOut.mock.calls.length
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Retry sign-out' })) })
  expect(mocks.signOut).toHaveBeenCalledTimes(attempts + 1)
  mocks.signOut.mockImplementation(async () => changeAuth(false))
  await act(async () => { fireEvent(window, new Event('online')) })
  expect(signIn()).toBeVisible()
})

it('does not queue Clerk sign-out or open staff pages before Clerk has loaded', async () => {
  useSharedDeviceSession()
  changeAuth(true, false)
  mocks.signOut.mockImplementation(async () => changeAuth(false))
  openKioskWithStaffSignIn()
  submitSupervisorPin()
  await act(async () => undefined)
  expect(mocks.signOut).not.toHaveBeenCalled()
  expect(finishing()).toBeVisible()
  staffRoute()
  expect(workspace()).not.toBeInTheDocument()
  await act(async () => changeAuth(true))
  expect(mocks.signOut).toHaveBeenCalledTimes(1)
  expect(signIn()).toBeVisible()
})

it('allows retry after the limit without granting late Clerk calls a redirect', async () => {
  vi.useFakeTimers()
  try {
    useSharedDeviceSession()
    const operation = holdClerkSignOut()
    openKioskWithStaffSignIn()
    submitSupervisorPin()
    await act(async () => undefined)
    await tick(20_000)
    expect(screen.getByRole('button', { name: 'Retry sign-out' })).toBeEnabled()
    expect(mocks.signOut.mock.calls.every(([callback]) => typeof callback === 'function')).toBe(true)
    await act(async () => operation.finish())
    expect(workspace()).not.toBeInTheDocument()
    expect(finishing()).toBeVisible()
    await act(async () => changeAuth(false))
    expect(signIn()).toBeVisible()
  } finally { vi.useRealTimers() }
})

it('keeps a second tab out of the workspace and dismisses its open PIN dialog', async () => {
  useSharedDeviceSession()
  holdClerkSignOut()
  const first = openKioskWithStaffSignIn()
  const second = openKioskWithStaffSignIn()
  const firstTab = within(first.container)
  const secondTab = within(second.container)
  fireEvent.click(secondTab.getByRole('button', { name: exitButton }))
  expect(screen.getByRole('alertdialog')).toBeVisible()
  fireEvent.click(firstTab.getByRole('button', { name: exitButton }))
  const dialog = screen.getAllByRole('alertdialog').at(-1)!
  fireEvent.change(within(dialog).getByLabelText('Supervisor PIN'), { target: { value: '0000' } })
  await act(async () => { fireEvent.click(within(dialog).getByRole('button', { name: 'Turn off time clock' })) })
  fireEvent(window, new Event('storage'))
  expect(screen.queryByRole('alertdialog')).not.toBeInTheDocument()
  fireEvent.click(secondTab.getByRole('button', { name: 'Open staff route' }))
  expect(secondTab.getByRole('heading', { name: 'Finishing sign-out' })).toBeVisible()
  expect(secondTab.queryByRole('heading', { name: 'Staff workspace' })).not.toBeInTheDocument()
})

it('holds a tab with stale Clerk state even if the peer already removed the exit marker', async () => {
  sessionStorage.clear()
  holdClerkSignOut()
  openKioskWithStaffSignIn('/admin')
  expect(workspace()).toBeVisible()
  fireEvent(window, new StorageEvent('storage', { key: 'aire_kiosk_pending_exit', newValue: 'peer-exit' }))
  expect(workspace()).not.toBeInTheDocument()
  expect(finishing()).toBeVisible()
  await act(async () => changeAuth(false))
  expect(signIn()).toBeVisible()
})

it('keeps the staff route closed when retry confirms a timed-out lock had worked', async () => {
  vi.useFakeTimers()
  try {
    useSharedDeviceSession()
    holdClerkSignOut()
    mocks.lockKiosk.mockImplementationOnce(() => new Promise(() => undefined))
      .mockResolvedValueOnce({ status: 401, code: 'kiosk_device_revoked' })
    openKioskWithStaffSignIn()
    submitSupervisorPin()
    await tick(20_000)
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Turn off time clock' })) })
    staffRoute()
    expect(workspace()).not.toBeInTheDocument()
    expect(finishing()).toBeVisible()
    expect(mocks.lockKiosk).toHaveBeenCalledTimes(2)
    await act(async () => changeAuth(false))
    expect(signIn()).toBeVisible()
  } finally { vi.useRealTimers() }
})

it('finishes the exit when the lock answer arrives after the limit', async () => {
  vi.useFakeTimers()
  try {
    useSharedDeviceSession()
    holdClerkSignOut()
    const operation = deferred<{ status: number }>()
    mocks.lockKiosk.mockReturnValueOnce(operation.promise)
    openKioskWithStaffSignIn()
    submitSupervisorPin()
    await tick(20_000)
    expect(within(screen.getByRole('alertdialog')).getByRole('alert')).toHaveTextContent('Check your internet connection, then try again.')
    await act(async () => operation.finish({ status: 204 }))
    expect(finishing()).toBeVisible()
    staffRoute()
    expect(workspace()).not.toBeInTheDocument()
    await act(async () => changeAuth(false))
    expect(signIn()).toBeVisible()
  } finally { vi.useRealTimers() }
})

it('keeps the workspace closed when an admin ends the clock before the manager is signed out', async () => {
  useSharedDeviceSession()
  holdClerkSignOut()
  openKioskWithStaffSignIn()
  mocks.aireKioskVerify.mockResolvedValue({ code: 'kiosk_device_revoked', error: 'Kiosk is locked.', status: 422 })
  await verifyEmployee()
  expect(finishing()).toBeVisible()
  staffRoute()
  expect(workspace()).not.toBeInTheDocument()
  await act(async () => changeAuth(false))
  expect(signIn()).toBeVisible()
})

it('keeps the workspace closed when the clock expires before the manager is signed out', async () => {
  vi.useFakeTimers()
  try {
    localStorage.setItem('aire_kiosk_access_session', JSON.stringify({ token: 'access', expiresAt: new Date(Date.now() + 90_000).toISOString(), unlockedBy: 'QA' }))
    sessionStorage.clear()
    holdClerkSignOut()
    openKioskWithStaffSignIn()
    await tick(125_000)
    expect(finishing()).toBeVisible()
    staffRoute()
    expect(workspace()).not.toBeInTheDocument()
    await act(async () => changeAuth(false))
    expect(signIn()).toBeVisible()
  } finally { vi.useRealTimers() }
})

it('lets a newly turned-on clock recover if sign-out hangs', async () => {
  vi.useFakeTimers()
  try {
    sessionStorage.clear()
    holdClerkSignOut()
    mocks.createAdminKioskSession.mockResolvedValue({ data: newDevice })
    openKioskWithStaffSignIn()
    startUnlock()
    await act(async () => undefined)
    await tick(20_000)
    expect(screen.getByRole('button', { name: 'Retry sign-out' })).toBeEnabled()
    mocks.signOut.mockImplementation(async () => changeAuth(false))
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Retry sign-out' })) })
    expect(screen.getByText('Waiting for PIN')).toBeVisible()
    expect(mocks.revokeKioskSession).not.toHaveBeenCalled()
  } finally { vi.useRealTimers() }
})

it('ignores a late failure from the stored-device sign-out after another tab replaces it', async () => {
  useSharedDeviceSession()
  const operation = holdClerkSignOut()
  openKioskWithStaffSignIn()
  const replacement = JSON.stringify({ token: 'replacement', expiresAt: newDevice.expires_at, unlockedBy: 'Casey Fixture' })
  localStorage.setItem('aire_kiosk_access_session', replacement)
  fireEvent(window, new Event('storage'))
  await act(async () => operation.fail(new Error('Provider unavailable')))
  expect(localStorage.getItem('aire_kiosk_access_session')).toBe(replacement)
  expect(mocks.revokeKioskSession).not.toHaveBeenCalled()
})

const newDevice = { kiosk_access_token: 'fictional-device', expires_at: '2099-01-01T00:00:00Z', unlocked_by: { full_name: 'Casey Fixture' } }

function startUnlock() {
  fireEvent.click(screen.getByRole('button', { name: 'Unlock kiosk' }))
  fireEvent.click(screen.getByRole('button', { name: 'Turn on time clock' }))
}

it('revokes an abandoned unlock without publishing it or signing the manager out, even if the first revoke fails', async () => {
  vi.useFakeTimers()
  try {
    sessionStorage.clear()
    const operation = deferred<{ data: typeof newDevice }>()
    mocks.createAdminKioskSession.mockReturnValueOnce(operation.promise)
    mocks.revokeKioskSession.mockResolvedValueOnce({ error: 'Failed to fetch' })
    openKioskWithStaffSignIn()
    startUnlock()
    fireEvent.click(screen.getByRole('button', { name: 'Open public route' }))
    await act(async () => operation.finish({ data: newDevice }))
    expect(screen.getByRole('heading', { name: 'Public site' })).toBeVisible()
    expect(localStorage.getItem('aire_kiosk_access_session')).toBeNull()
    expect(mocks.signOut).not.toHaveBeenCalled()
    expect(mocks.revokeKioskSession).toHaveBeenCalledWith(newDevice.kiosk_access_token)
    await tick(30_000)
    expect(mocks.revokeKioskSession).toHaveBeenCalledTimes(2)
  } finally { vi.useRealTimers() }
})

it('keeps the supervisor PIN dialog open when the worker behind it times out', async () => {
  vi.useFakeTimers()
  try {
    render(<MemoryRouter><AireKiosk /></MemoryRouter>)
    fireEvent.click(screen.getByRole('button', { name: '1' }))
    fireEvent.click(screen.getByRole('button', { name: exitButton }))
    fireEvent.change(screen.getByLabelText('Supervisor PIN'), { target: { value: '8642' } })
    await act(async () => { await vi.advanceTimersByTimeAsync(41_000) })
    expect(screen.getByLabelText('Supervisor PIN')).toHaveValue('8642')
    expect(screen.getByText('——————')).toBeInTheDocument()
  } finally { vi.useRealTimers() }
})
