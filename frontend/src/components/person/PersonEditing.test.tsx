import '@testing-library/jest-dom'
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { createMemoryRouter, Link, RouterProvider, useLocation } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { AdminUser } from '../../lib/api'
import { ToastProvider } from '../ui'
import { mockMatchMedia } from '../../test/matchMedia'
import { AccessTab } from './AccessTab'
import { EmploymentTab } from './EmploymentTab'
import { ResetPinSheet } from './ResetPinSheet'
import { EndEmploymentFlow } from './EndEmploymentFlow'

const mocks = vi.hoisted(() => ({ resetPin: vi.fn(), save: vi.fn(), person: vi.fn(), preview: vi.fn(), terminate: vi.fn(), reactivate: vi.fn(), settings: vi.fn(), categories: vi.fn(), resend: vi.fn() }))
vi.mock('../../lib/api/people', () => ({ peopleApi: { resetPin: mocks.resetPin, save: mocks.save, person: mocks.person, terminationPreview: mocks.preview, terminate: mocks.terminate, reactivate: mocks.reactivate } }))
vi.mock('../../lib/api', () => ({ api: { getAdminAppSettings: mocks.settings, getAdminTimeCategories: mocks.categories, resendInvite: mocks.resend } }))
const auth = vi.hoisted(() => ({ value: { currentUser: { id: 99 }, userRole: 'admin' } }))
vi.mock('../../contexts/AuthContext', () => ({ useAuthContext: () => auth.value }))

const person = {
  id: 7, admin_edit_version: 4, email: 'ana@aire.test', first_name: 'Ana', last_name: 'Rivera', full_name: 'Ana Rivera', display_name: 'Ana Rivera',
  role: 'employee', assignable_roles: ['employee', 'manager'], can_change_access: true, is_active: true, personal_access_enabled: true, has_clerk_account: true,
  employment_status: 'active', staff_title: 'Instructor', is_intern: false, time_tracking_enabled: true, kiosk_enabled: true, kiosk_pin_configured: true,
  approval_group_keys: ['cfi'], time_category_ids: [1], time_categories: [{ id: 1, name: 'Instruction', key: 'instruction' }],
  my_pay_enabled: false, public_team_enabled: false, public_team_name: null, public_team_title: null, public_team_sort_order: 0,
  public_team_photo_position_x: 50, public_team_photo_position_y: 50,
} as AdminUser
const preview = { admin_edit_version: 4, waiting_shifts: 1, waiting_hours: 11.5, waiting_overtime_hours: 6, open_clock: false, open_pay_stub_links: 2, open_pay_stub_requests: 0, open_leave_requests: 1, pending_leave_requests: 1, approved_leave_requests: 0, effective_on: '2026-11-14' }
let restoreMedia = () => {}
const onSaved = vi.fn()
function Address() { const location = useLocation(); return <output aria-label="Address">{location.pathname}{location.search}</output> }
function open(element: React.ReactNode) {
  return render(<ToastProvider><RouterProvider router={createMemoryRouter([{ path: '*', element: <>{element}<Link to="?tab=employment">Other tab</Link><Address /></> }], { initialEntries: ['/admin/users/7?tab=access'] })} /></ToastProvider>)
}
function access(user = person) {
  return open(<AccessTab user={user} myPayForEveryone={false} myPayError={null} onDelete={vi.fn()} onResetPin={vi.fn()} onSaved={onSaved} />)
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.useFakeTimers({ toFake: ['Date'] }); vi.setSystemTime(new Date('2026-11-14T02:00:00Z'))
  restoreMedia = mockMatchMedia({ width: 1280 })
  auth.value = { currentUser: { id: 99 }, userRole: 'admin' }
  mocks.settings.mockResolvedValue({ data: { approval_groups: [{ key: 'cfi', label: 'CFI' }, { key: 'ops', label: 'Operations' }] } })
  mocks.categories.mockResolvedValue({ data: { time_categories: [{ id: 1, name: 'Instruction', is_active: true }, { id: 2, name: 'Ground', is_active: true }] } })
  mocks.save.mockResolvedValue({ data: { user: { ...person, admin_edit_version: 5 } } })
  mocks.preview.mockResolvedValue({ data: { preview } })
  mocks.terminate.mockResolvedValue({ data: { user: { ...person, employment_status: 'terminated', admin_edit_version: 5 } } })
  mocks.reactivate.mockResolvedValue({ data: { user: person } })
})
afterEach(() => { restoreMedia(); vi.useRealTimers() })

describe('Access', () => {
  it('saves role and My Pay together with the loaded version and names the role change', async () => {
    access()
    fireEvent.click(screen.getByRole('radio', { name: /^Manager/ }))
    fireEvent.click(screen.getByRole('switch', { name: 'My Pay' }))
    expect(screen.getByRole('region', { name: 'Unsaved changes' })).toHaveTextContent('Role: Employee → Manager')
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(mocks.save).toHaveBeenCalledWith(7, expect.objectContaining({ admin_edit_version: 4, role: 'manager', my_pay_enabled: true }), undefined))
    expect(onSaved).toHaveBeenCalledWith(expect.objectContaining({ admin_edit_version: 5 }), undefined)
  })
  it('shows Admin unavailable and hides Owner for admins; owners may select both', () => {
    const rendered = access()
    expect(screen.getByRole('radio', { name: /^Admin/ })).toBeDisabled()
    expect(screen.queryByRole('radio', { name: /^Owner/ })).not.toBeInTheDocument()
    rendered.unmount()
    auth.value.userRole = 'owner'
    access({ ...person, assignable_roles: ['employee', 'manager', 'admin', 'owner'] })
    expect(screen.getByRole('radio', { name: /^Admin/ })).toBeEnabled()
    expect(screen.getByRole('radio', { name: /^Owner/ })).toBeEnabled()
  })
  it('explains self role and sign-in restrictions', () => {
    auth.value.currentUser.id = 7
    access({ ...person, assignable_roles: [] })
    expect(screen.getByText("You can't change your own role.")).toBeInTheDocument()
    expect(screen.getByRole('radio', { name: /^Manager/ })).toBeDisabled()
    expect(screen.getByRole('switch', { name: 'Personal sign-in' })).toBeDisabled()
  })
  it('keeps the draft on a 409, prevents stale retry and offers reload', async () => {
    mocks.save.mockResolvedValue({ error: 'Someone else changed this person since you opened it. Nothing was saved. Reload to see their changes.', status: 409 })
    mocks.person.mockResolvedValue({ data: { user: { ...person, role: 'admin', admin_edit_version: 5 } } })
    access()
    fireEvent.click(screen.getByRole('radio', { name: /^Manager/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Nothing was saved.')
    expect(screen.getByRole('radio', { name: /^Manager/ })).toBeChecked()
    expect(onSaved).not.toHaveBeenCalled()
    expect(screen.getByRole('button', { name: 'Save' })).toBeDisabled()
    fireEvent.click(screen.getByRole('button', { name: 'Reload person' }))
    await waitFor(() => expect(onSaved).toHaveBeenCalledWith(expect.objectContaining({ role: 'admin', admin_edit_version: 5 }), undefined))
  })
  it.each(['Access', 'Employment'])('keeps %s conflict recovery after Discard and a failed reload', async (tab) => {
    const conflict = 'Someone else changed this person. Nothing was saved. Reload to see their changes.'
    mocks.save.mockResolvedValue({ error: conflict, status: 409 })
    mocks.person.mockResolvedValueOnce({ error: 'Offline' }).mockResolvedValueOnce({ data: { user: { ...person, admin_edit_version: 5 } } })
    if (tab === 'Access') access()
    else open(<EmploymentTab user={person} onSaved={onSaved} />)
    const change = () => tab === 'Access'
      ? fireEvent.click(screen.getByRole('radio', { name: /^Manager/ }))
      : fireEvent.change(screen.getByRole('textbox', { name: 'Job title' }), { target: { value: 'Draft' } })
    await screen.findByRole('switch', { name: tab === 'Access' ? 'My Pay' : 'Tracks work hours' })
    change()
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await screen.findByText(conflict)
    fireEvent.click(screen.getByRole('button', { name: 'Discard' }))
    expect(screen.getByRole('alert')).toHaveTextContent(conflict)
    change()
    expect(screen.getByRole('button', { name: 'Save' })).toBeDisabled()
    fireEvent.click(screen.getByRole('button', { name: 'Reload person' }))
    await waitFor(() => expect(mocks.person).toHaveBeenCalledTimes(1))
    expect(screen.getByRole('alert')).toHaveTextContent(conflict)
    fireEvent.click(screen.getByRole('button', { name: 'Reload person' }))
    await waitFor(() => expect(screen.queryByText(conflict)).not.toBeInTheDocument())
    change()
    mocks.save.mockResolvedValue({ data: { user: { ...person, admin_edit_version: 6 } } })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(mocks.save).toHaveBeenLastCalledWith(7, expect.objectContaining({ admin_edit_version: 5 }), tab === 'Access' ? undefined : null))
    await waitFor(() => expect(screen.queryByRole('region', { name: 'Unsaved changes' })).not.toBeInTheDocument())
  })
  it('shows saved local changes with a non-blocking Clerk sync notice', async () => {
    mocks.save.mockResolvedValue({ data: { user: { ...person, role: 'manager', admin_edit_version: 5 }, notice: 'Changes saved in AIRE, but the name could not sync to Clerk. Try again later.' } })
    access()
    fireEvent.click(screen.getByRole('radio', { name: /^Manager/ }))
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await screen.findByText(/Changes saved in AIRE, but the name could not sync to Clerk/)
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.queryByRole('region', { name: 'Unsaved changes' })).not.toBeInTheDocument()
  })
  it('keeps kiosk names editable when turning personal sign-in off', async () => {
    access()
    fireEvent.click(screen.getByRole('switch', { name: 'Personal sign-in' }))
    fireEvent.change(screen.getByRole('textbox', { name: 'Kiosk first name' }), { target: { value: 'Ana María' } })
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(mocks.save).toHaveBeenCalledWith(7, expect.objectContaining({ personal_access_enabled: false, first_name: 'Ana María', last_name: 'Rivera' }), undefined))
  })
  it('guards tab navigation, keeps the draft, then discards it on request', async () => {
    access()
    fireEvent.click(screen.getByRole('radio', { name: /^Manager/ }))
    fireEvent.click(screen.getByRole('link', { name: 'Other tab' }))
    fireEvent.click(within(await screen.findByRole('alertdialog', { name: 'Leave without saving?' })).getByRole('button', { name: 'Keep editing' }))
    expect(screen.getByLabelText('Address')).toHaveTextContent('tab=access')
    expect(screen.getByRole('radio', { name: /^Manager/ })).toBeChecked()
    fireEvent.click(screen.getByRole('link', { name: 'Other tab' }))
    fireEvent.click(within(await screen.findByRole('alertdialog')).getByRole('button', { name: 'Discard changes' }))
    await waitFor(() => expect(screen.getByLabelText('Address')).toHaveTextContent('tab=employment'))
    expect(screen.getByRole('radio', { name: /^Employee/ })).toBeChecked()
  })
})

describe('Employment', () => {
  it('collects work setup and website changes into one versioned save', async () => {
    open(<EmploymentTab user={person} onSaved={onSaved} />)
    fireEvent.change(screen.getByRole('textbox', { name: 'Job title' }), { target: { value: 'Senior instructor' } })
    fireEvent.click(await screen.findByRole('checkbox', { name: 'Operations' }))
    fireEvent.click(screen.getByRole('checkbox', { name: 'Ground' }))
    fireEvent.click(screen.getByRole('switch', { name: 'Intern' }))
    fireEvent.click(screen.getByRole('button', { name: 'Edit profile' }))
    const sheet = screen.getByRole('dialog', { name: 'Website profile' })
    fireEvent.change(within(sheet).getByRole('textbox', { name: 'Bio' }), { target: { value: 'Flight instructor based in Guam.' } })
    fireEvent.change(within(sheet).getByRole('spinbutton', { name: 'Display order' }), { target: { value: '3' } })
    fireEvent.click(within(sheet).getByRole('button', { name: 'Done' }))
    expect(mocks.save).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole('button', { name: 'Save' }))
    await waitFor(() => expect(mocks.save).toHaveBeenCalledWith(7, expect.objectContaining({ admin_edit_version: 4,
      staff_title: 'Senior instructor', approval_groups: ['cfi', 'ops'], time_category_ids: [1, 2], is_intern: true,
      public_team_bio: 'Flight instructor based in Guam.', public_team_sort_order: 3 }), null))
  })
  it('keeps the only access path enabled for kiosk-only staff', async () => {
    open(<EmploymentTab user={{ ...person, personal_access_enabled: false }} onSaved={onSaved} />)
    expect(await screen.findByRole('switch', { name: 'Tracks work hours' })).toBeDisabled()
    expect(screen.getByText(/Enable personal sign-in in Access before turning this off/)).toBeInTheDocument()
  })
  it('rejects an oversized photo without losing other draft changes', () => {
    open(<EmploymentTab user={person} onSaved={onSaved} />)
    fireEvent.change(screen.getByRole('textbox', { name: 'Job title' }), { target: { value: 'Retained title' } })
    fireEvent.click(screen.getByRole('button', { name: 'Edit profile' }))
    const file = new File(['tiny'], 'portrait.png', { type: 'image/png' })
    Object.defineProperty(file, 'size', { value: 16 * 1024 * 1024 })
    fireEvent.change(screen.getByLabelText('Photo'), { target: { files: [file] } })
    expect(screen.getByRole('alert')).toHaveTextContent('smaller than 15 MB')
    fireEvent.click(screen.getByRole('button', { name: 'Done' }))
    expect(screen.getByRole('textbox', { name: 'Job title' })).toHaveValue('Retained title')
    expect(mocks.save).not.toHaveBeenCalled()
  })
  it('requires a reload after stale reactivation and retries with the refreshed version', async () => {
    const ended = { ...person, employment_status: 'terminated', is_active: false } as AdminUser
    mocks.reactivate.mockResolvedValueOnce({ error: 'Nothing was saved. Reload to see their changes.', status: 409 })
    mocks.person.mockResolvedValue({ data: { user: { ...ended, admin_edit_version: 5 } } })
    open(<EmploymentTab user={ended} onSaved={onSaved} />)
    const confirm = () => {
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate…' }))
      fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Reactivate' }))
    }
    confirm()
    await screen.findByRole('button', { name: 'Reload person' })
    expect(screen.getByRole('button', { name: 'Reactivate…' })).toBeDisabled()
    fireEvent.click(screen.getByRole('button', { name: 'Reload person' }))
    await waitFor(() => expect(screen.getByRole('button', { name: 'Reactivate…' })).toBeEnabled())
    confirm()
    await waitFor(() => expect(mocks.reactivate).toHaveBeenLastCalledWith(7, 5))
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Reactivate…' })).not.toBeInTheDocument())
  })
  it('clears an ordinary reactivation error after a successful retry', async () => {
    mocks.reactivate.mockResolvedValueOnce({ error: 'Temporarily unavailable', status: 503 })
    open(<EmploymentTab user={{ ...person, employment_status: 'terminated', is_active: false }} onSaved={onSaved} />)
    const confirm = () => {
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate…' }))
      fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Reactivate' }))
    }
    confirm()
    await screen.findByText('Temporarily unavailable')
    expect(screen.queryByRole('button', { name: 'Reload person' })).not.toBeInTheDocument()
    confirm()
    await waitFor(() => expect(screen.queryByText('Temporarily unavailable')).not.toBeInTheDocument())
    expect(onSaved).toHaveBeenCalledWith(person, undefined)
  })
  it('offers accurate reactivation for inactive people without a termination record', () => {
    open(<EmploymentTab user={{ ...person, is_active: false, employment_status: 'inactive' }} onSaved={onSaved} />)
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate…' }))
    expect(screen.getByRole('alertdialog')).toHaveTextContent('If no saved setup exists, keeps their current sign-in, time tracking and kiosk settings.')
    expect(screen.getByRole('alertdialog')).toHaveTextContent('Old PINs are revoked.')
  })
  it('reactivates with the loaded version and preserves the new PIN response', async () => {
    mocks.reactivate.mockResolvedValue({ data: { user: person, kiosk_pin: '123456' } })
    open(<EmploymentTab user={{ ...person, employment_status: 'terminated', is_active: false, termination_effective_on: '2026-11-11', terminated_by: { id: 2, full_name: 'Chels Santos' } }} onSaved={onSaved} />)
    expect(screen.getByText(/Employment ended .* by Chels Santos/)).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate…' }))
    fireEvent.click(within(screen.getByRole('alertdialog')).getByRole('button', { name: 'Reactivate' }))
    await waitFor(() => expect(mocks.reactivate).toHaveBeenCalledWith(7, 4))
    expect(onSaved).toHaveBeenCalledWith(person, '123456')
  })
})

describe('End employment', () => {
  it('uses singular consequences and safely blocks a five-digit year', async () => {
    mocks.preview.mockResolvedValue({ data: { preview: { ...preview, open_pay_stub_links: 1, open_pay_stub_requests: 1, pending_leave_requests: 1, approved_leave_requests: 1 } } })
    open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    await screen.findByText('1 open pay stub link revoked.')
    expect(screen.getByText('1 open pay stub request closed.')).toBeInTheDocument()
    expect(screen.getByText('1 pending leave request is cancelled, regardless of dates.')).toBeInTheDocument()
    fireEvent.change(screen.getByLabelText(/Last day worked/), { target: { value: '10000-11-14' } })
    expect(await screen.findByText(/starting after the last day worked/)).toBeInTheDocument()
    fireEvent.change(screen.getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana Rivera' } })
    expect(screen.getByRole('button', { name: 'End employment' })).toBeDisabled()
  })

  it('requires the full name before submitting date and version', async () => {
    const close = vi.fn()
    open(<EndEmploymentFlow user={person} onClose={close} onEnded={onSaved} />)
    const dialog = screen.getByRole('alertdialog')
    await within(dialog).findByText('Not clocked in right now.')
    const confirm = within(dialog).getByRole('button', { name: 'End employment' })
    expect(confirm).toBeDisabled()
    expect(dialog).toHaveTextContent('2 open pay stub links revoked.')
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana' } })
    expect(confirm).toBeDisabled()
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana Rivera' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(mocks.terminate).toHaveBeenCalledWith(7, { admin_edit_version: 4, effective_on: '2026-11-14', confirm_name: 'Ana Rivera', reason: undefined }))
    expect(close).toHaveBeenCalled()
  })
  it('then says what AIRE turned off and that Payroll still has to be told', async () => {
    mocks.terminate.mockResolvedValue({ data: { user: { ...person, employment_status: 'terminated', is_active: false, termination_effective_on: '2026-11-12', admin_edit_version: 5 } } })
    open(<EmploymentTab user={person} onSaved={onSaved} />)
    fireEvent.click(await screen.findByRole('button', { name: /^End Ana Rivera's employment/ }))
    const dialog = screen.getByRole('alertdialog')
    await within(dialog).findByText('Not clocked in right now.')
    fireEvent.change(within(dialog).getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana Rivera' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'End employment' }))

    const done = await screen.findByRole('dialog', { name: "Ana Rivera's employment ended" })
    expect(done).toHaveTextContent('Their sign-in, the kiosk and My Pay.')
    expect(done).toHaveTextContent('Leave that was waiting, or approved to start after Nov 12, 2026.')
    expect(done).toHaveTextContent("Cornerstone Payroll wasn't told. Let them know so the final pay and forms are right.")
    expect(done.contains(document.activeElement)).toBe(true)
    fireEvent.click(within(done).getByRole('button', { name: 'Done' }))
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(screen.getByRole('heading', { name: 'Employment ended' })).toBeInTheDocument()
  })
  it('refreshes leave cancellation counts for the selected last day worked', async () => {
    mocks.preview.mockImplementation(async (_id, date) => ({ data: { preview: { ...preview, effective_on: date, pending_leave_requests: 2, approved_leave_requests: date === '2026-11-11' ? 3 : 0 } } }))
    open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    await screen.findByText(/0 approved leave requests starting after/)
    fireEvent.change(screen.getByLabelText(/Last day worked/), { target: { value: '2026-11-11' } })
    await screen.findByText(/3 approved leave requests starting after Wed, Nov 11/)
    expect(screen.getByText(/2 pending leave requests are cancelled, regardless of dates/)).toBeInTheDocument()
    expect(mocks.preview).toHaveBeenLastCalledWith(7, '2026-11-11')
    expect(screen.getByText(/Earlier approved leave stays unchanged/)).toBeInTheDocument()
  })
  it('explains a short PIN without changing the accepted server range', () => {
    open(<ResetPinSheet open userId={7} version={4} name="Ana Rivera" onClose={vi.fn()} onReset={onSaved} />)
    fireEvent.change(screen.getByLabelText('New PIN'), { target: { value: '123' } })
    expect(screen.getByText('PINs are 4–8 digits.')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Save this PIN' })).toBeDisabled()
  })

  it('blocks an open clock even after the full name is typed', async () => {
    mocks.preview.mockResolvedValue({ data: { preview: { ...preview, open_clock: true } } })
    open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    await screen.findByText('Clocked in right now: clock them out first.')
    fireEvent.change(screen.getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana Rivera' } })
    expect(screen.getByRole('button', { name: 'End employment' })).toBeDisabled()
    expect(mocks.terminate).not.toHaveBeenCalled()
  })
  it('fails closed when the preview fails or its version changed', async () => {
    mocks.preview.mockResolvedValue({ error: 'Connection lost' })
    const rendered = open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    await screen.findByText('Connection lost')
    expect(screen.getByRole('button', { name: 'End employment' })).toBeDisabled()
    rendered.unmount()
    mocks.preview.mockResolvedValue({ data: { preview: { ...preview, admin_edit_version: 5 } } })
    open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    await screen.findByText(/This person changed/)
    expect(screen.getByRole('button', { name: 'End employment' })).toBeDisabled()
  })
  it('uses a phone sheet with full-name confirmation', async () => {
    restoreMedia(); restoreMedia = mockMatchMedia({ width: 390 })
    open(<EndEmploymentFlow user={person} onClose={vi.fn()} onEnded={onSaved} />)
    expect(screen.getByRole('dialog', { name: "End Ana Rivera's employment" })).toBeInTheDocument()
    await screen.findByText('Not clocked in right now.')
    expect(screen.getByRole('button', { name: 'End employment' })).toBeDisabled()
    fireEvent.change(screen.getByRole('textbox', { name: 'Type Ana Rivera to confirm' }), { target: { value: 'Ana Rivera' } })
    expect(screen.getByRole('button', { name: 'End employment' })).toBeEnabled()
  })
})


describe('PIN reset', () => {
  it('blocks a stale reset until reload, then sends the fresh version and shows the PIN once', async () => {
    mocks.resetPin.mockResolvedValueOnce({ error: 'Someone else changed this person. Reload to see their changes.', status: 409 })
      .mockResolvedValueOnce({ data: { user: { ...person, admin_edit_version: 6 }, kiosk_pin: '849271' } })
    mocks.person.mockResolvedValue({ data: { user: { ...person, admin_edit_version: 5 } } })
    open(<ResetPinSheet open userId={7} version={4} name="Ana Rivera" onClose={vi.fn()} onReset={onSaved} />)
    fireEvent.click(screen.getByRole('button', { name: 'Make a PIN for me' }))
    await screen.findByRole('button', { name: 'Reload person' })
    expect(mocks.resetPin).toHaveBeenCalledWith(7, 4, undefined)
    expect(screen.getByRole('button', { name: 'Make a PIN for me' })).toBeDisabled()
    fireEvent.click(screen.getByRole('button', { name: 'Reload person' }))
    await waitFor(() => expect(screen.getByRole('button', { name: 'Make a PIN for me' })).toBeEnabled())
    fireEvent.click(screen.getByRole('button', { name: 'Make a PIN for me' }))
    await screen.findByText('849271')
    expect(mocks.resetPin).toHaveBeenLastCalledWith(7, 5, undefined)
    fireEvent.click(screen.getByRole('button', { name: 'Done' }))
    expect(screen.queryByText('849271')).not.toBeInTheDocument()
  })
})
