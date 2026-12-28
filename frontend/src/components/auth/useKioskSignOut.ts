import { useCallback, useEffect, useState } from 'react'
import { useAuth, useClerk } from '@clerk/clerk-react'

const SIGN_OUT_LIMIT_MS = 20_000
const AUTO_RETRY_MS = 30_000

// Clerk's callback overload replaces its default post-sign-out navigation.
const stayOnPage = () => undefined

export function useKioskSignOut(enabled: boolean) {
  const clerk = useClerk()
  const { isLoaded, isSignedIn } = useAuth({ treatPendingAsSignedOut: false })
  const signedOut = clerk.loaded && isLoaded && isSignedIn === false
    && !clerk.client?.signedInSessions.length
  const needed = enabled && !signedOut
  const [attempt, setAttempt] = useState(0)
  const [canRetry, setCanRetry] = useState(false)

  const retry = useCallback(() => {
    if (!clerk.loaded) {
      // The SDK script itself can fail to start on an offline reload.
      window.location.reload()
      return
    }
    setCanRetry(false)
    setAttempt(previous => previous + 1)
  }, [clerk])

  const loaded = clerk.loaded
  useEffect(() => {
    if (!needed) return

    let current = true
    const limit = setTimeout(() => setCanRetry(true), SIGN_OUT_LIMIT_MS)
    let automaticRetry: ReturnType<typeof setTimeout> | undefined
    window.addEventListener('online', retry)
    if (loaded) {
      automaticRetry = setTimeout(retry, AUTO_RETRY_MS)
      void clerk.signOut(stayOnPage).catch(() => {
        if (current) setCanRetry(true)
      })
    }

    return () => {
      current = false
      clearTimeout(limit)
      clearTimeout(automaticRetry)
      window.removeEventListener('online', retry)
    }
  }, [attempt, clerk, loaded, needed, retry])

  return { signedOut, canRetry: needed && canRetry, retry }
}
