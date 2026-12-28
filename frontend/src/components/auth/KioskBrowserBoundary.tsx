import { useCallback, useEffect, useLayoutEffect, useState, useSyncExternalStore, type ReactNode } from 'react'
import { Navigate, useLocation, useNavigate } from 'react-router-dom'
import { useAuthContext } from '../../contexts/AuthContext'
import { KIOSK_EXIT_STORAGE_KEY, finishKioskExit, readKioskSession, readPendingKioskExit, subscribeKioskStorage } from '../../lib/kioskSession'
import { useKioskSignOut } from './useKioskSignOut'

const hasDeviceSession = () => !!readKioskSession()

export function KioskBrowserBoundary({ children }: { children: ReactNode }) {
  const location = useLocation()
  const navigate = useNavigate()
  const active = useSyncExternalStore(subscribeKioskStorage, hasDeviceSession)
  const pendingExit = useSyncExternalStore(subscribeKioskStorage, readPendingKioskExit)
  const [heldExit, setHeldExit] = useState(pendingExit)
  // A peer tab can finish first. Keep this tab closed until its own Clerk
  // state catches up, too.
  if (pendingExit && pendingExit !== heldExit) setHeldExit(pendingExit)
  useLayoutEffect(() => {
    const holdPeerExit = (event: StorageEvent) => {
      // Keep the creation notification even if the other tab has already
      // removed the marker by the time this tab processes its storage events.
      if (event.key === KIOSK_EXIT_STORAGE_KEY && event.newValue) setHeldExit(event.newValue)
    }
    window.addEventListener('storage', holdPeerExit)
    return () => window.removeEventListener('storage', holdPeerExit)
  }, [])

  const completeExit = useCallback(() => {
    if (!heldExit || !finishKioskExit(heldExit)) return
    setHeldExit(null)
    if (!readKioskSession()) navigate('/admin', { replace: true })
  }, [heldExit, navigate])

  if (heldExit) return <KioskExit onComplete={completeExit} />
  if (active && location.pathname !== '/kiosk') return <Navigate to="/kiosk" replace />
  return children
}

function KioskExit({ onComplete }: { onComplete: () => void }) {
  const { isClerkEnabled } = useAuthContext()
  return isClerkEnabled
    ? <ClerkKioskExit onComplete={onComplete} />
    : <FinishingSignOut canRetry retry={() => window.location.reload()} />
}

function ClerkKioskExit({ onComplete }: { onComplete: () => void }) {
  const { signedOut, canRetry, retry } = useKioskSignOut(true)
  useEffect(() => {
    if (signedOut) onComplete()
  }, [signedOut, onComplete])
  return <FinishingSignOut canRetry={canRetry} retry={retry} />
}

function FinishingSignOut({ canRetry, retry }: { canRetry: boolean; retry: () => void }) {
  return (
    <main className="min-h-screen bg-slate-950 px-4 py-12 text-slate-100">
      <section className="mx-auto max-w-lg rounded-3xl border border-slate-800 bg-slate-900 p-6 sm:p-8">
        <h1 className="text-2xl font-semibold text-white">Finishing sign-out</h1>
        <p className="mt-3 text-slate-300">The time clock is off. This device will open staff sign-in after sign-out finishes.</p>
        <p className="mt-3 min-h-12 text-slate-300 sm:min-h-6" role="status">
          {canRetry ? 'Check your internet connection and try again.' : 'Waiting for sign-out to finish…'}
        </p>
        <button
          className="mt-5 min-h-11 rounded-control bg-cyan-400 px-4 py-2 text-sm font-semibold text-slate-950 hover:bg-cyan-300 disabled:bg-slate-800 disabled:text-slate-400"
          type="button"
          disabled={!canRetry}
          onClick={retry}
        >
          Retry sign-out
        </button>
      </section>
    </main>
  )
}
