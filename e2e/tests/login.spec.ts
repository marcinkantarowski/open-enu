import { expect, test } from '@playwright/test'
import { OWNER } from '../fixtures/accounts'
import { signIn } from '../fixtures/session'

/**
 * The session, as the browser actually holds it (ADR-0006).
 *
 * Three claims are made in that ADR and none of them can be checked anywhere but
 * here: the refresh token is an httpOnly cookie, the access token is NOT in any
 * storage the page can read, and a reload turns the cookie back into a session
 * without a login screen.
 */
test.describe('session', () => {
  test('an unauthenticated visit is sent to the login page', async ({ page }) => {
    await page.goto('/example')

    await expect(page).toHaveURL(/\/login/)
    // And remembers where it was going, rather than dropping the person on the
    // dashboard to navigate again.
    await expect(page).toHaveURL(/[?&]next=(%2F|\/)example/)
  })

  test('the shared components arrive with their styles', async ({ page }) => {
    await page.goto('/login')

    // The button's colour is a class used only inside the shared layer. If
    // Tailwind stops scanning that layer the class is silently never generated,
    // and the one thing this screen is for becomes white text on nothing.
    const background = await page.getByTestId('login-submit')
      .evaluate(element => getComputedStyle(element).backgroundColor)

    expect(background).not.toBe('rgba(0, 0, 0, 0)')
    expect(background).not.toBe('transparent')
  })

  test('wrong credentials are refused with one indistinguishable message', async ({ page }) => {
    await page.goto('/login')
    await page.getByTestId('login-email').fill(OWNER.email)
    await page.getByTestId('login-password').fill('definitely-not-the-password')
    await page.getByTestId('login-submit').click()

    await expect(page.getByTestId('login-error')).toBeVisible()
    await expect(page).toHaveURL(/\/login/)
  })

  test('signing in stores the refresh token in an httpOnly cookie and nothing else', async ({ page, context }) => {
    await signIn(page)

    const cookies = await context.cookies()
    const refresh = cookies.find(c => c.name.includes('refresh'))

    expect(refresh, 'the refresh token must be a cookie, not a JSON field the page keeps').toBeTruthy()
    expect(refresh!.httpOnly, 'an XSS must not be able to read it').toBe(true)
    expect(refresh!.sameSite, 'it must not ride along on a cross-site request').toBe('Strict')

    // The access token lives in memory only. Anything that survives the tab is
    // a credential an XSS could steal and use later.
    const stored = await page.evaluate(() => ({
      local: JSON.stringify(localStorage),
      session: JSON.stringify(sessionStorage),
    }))

    expect(stored.local).not.toMatch(/eyJ/)
    expect(stored.session).not.toMatch(/eyJ/)
  })

  test('a reload restores the session from the cookie instead of showing a login form', async ({ page }) => {
    await signIn(page)
    await page.reload()

    await expect(page.getByTestId('current-user')).toBeVisible()
    await expect(page).not.toHaveURL(/\/login/)
  })

  test('tabs opened together share the session instead of revoking it', async ({ page, context }) => {
    await signIn(page)

    // Every tab restores itself from the one refresh cookie, all at the same
    // moment - several people opened from a list, or a browser restoring its
    // tabs. Without one tab at a time, the second spends a token the first has
    // already rotated, the server reads it as a replay and revokes the session
    // in every tab.
    const tabs = await Promise.all([1, 2, 3, 4].map(() => context.newPage()))
    await Promise.all(tabs.map(tab => tab.goto('/')))
    for (const tab of tabs) {
      await expect(tab.getByTestId('current-user')).toBeVisible()
    }

    // And the session is still alive afterwards, not merely in the tabs that won.
    await page.reload()
    await expect(page.getByTestId('current-user')).toBeVisible()
    await expect(page).not.toHaveURL(/\/login/)
  })

  test('a busy server does not sign anyone out, and a refused session stops asking', async ({ page }) => {
    // The notification bell asks once a minute; the clock runs those minutes
    // without waiting for them.
    await page.clock.install()
    await signIn(page)

    // From here every call answers as if the access token had expired, and the
    // refresh answers what each half of the test needs.
    let refreshAnswer = 429
    let refreshes = 0
    let refusals = 0
    let calls = 0
    await page.route(/\/api\//, async (route) => {
      if (route.request().url().includes('/api/auth/refresh')) {
        refreshes++
        if (refreshAnswer === 401) refusals++
        await route.fulfill({
          status: refreshAnswer,
          contentType: 'application/json',
          headers: refreshAnswer === 429 ? { 'Retry-After': '60' } : {},
          body: JSON.stringify({ error: { code: refreshAnswer === 429 ? 'too_many_requests' : 'unauthorized', message: '' } }),
        })
        return
      }
      calls++
      await route.fulfill({ status: 401, contentType: 'application/json', body: JSON.stringify({ error: { code: 'unauthorized', message: '' } }) })
    })

    // A 429 on the refresh is the server's budget, not the end of the session:
    // the person stays signed in and the next call asks again. At 60 refreshes
    // an hour per address this signed a whole office out.
    await page.clock.runFor('02:30')
    // The 2:00 tick's call and its refresh may still be on the way when the clock stops.
    await expect.poll(() => refreshes, { message: 'the bell kept asking while the server was busy' }).toBeGreaterThan(1)
    await expect(page.getByTestId('current-user')).toBeVisible()
    await expect(page).not.toHaveURL(/\/login/)

    // A refusal does end it - once. A tab left open after its session ended must
    // not spend the address's budget every minute for as long as it is open.
    refreshAnswer = 401
    await page.clock.runFor('01:00')
    await expect.poll(() => refusals, { message: 'the refusal was never asked for' }).toBe(1)
    const callsAtRefusal = calls
    await page.clock.runFor('05:00')
    // Five more minutes of the bell, each one a 401 - and still the one refusal.
    await expect.poll(() => calls - callsAtRefusal, { message: 'the bell stopped asking' }).toBeGreaterThanOrEqual(4)
    expect(refusals, 'a refused session asked again').toBe(1)
  })

  test('signing out clears the session and the guard takes effect immediately', async ({ page }) => {
    await signIn(page)
    await page.getByTestId('sign-out').click()

    await expect(page).toHaveURL(/\/login/)

    await page.goto('/example')
    await expect(page).toHaveURL(/\/login/)
  })
})
