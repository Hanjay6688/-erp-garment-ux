import { defineConfig } from '@playwright/test'

const localUrl = 'http://127.0.0.1:4176'
const anonClaims = Buffer.from(JSON.stringify({ role: 'anon', ref: 'local' })).toString('base64url')

export default defineConfig({
  testDir: './tests/browser',
  testMatch: 'sales-payment-selection.spec.ts',
  workers: 1,
  use: {
    baseURL: localUrl,
    viewport: { width: 1440, height: 900 },
    serviceWorkers: 'block',
    launchOptions: { executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH },
  },
  webServer: {
    command: 'npx --no-install vite worker-demo --config vite.config.ts --mode cp6-disposable-test --host 127.0.0.1 --port 4176 --strictPort',
    url: localUrl,
    reuseExistingServer: false,
    env: {
      VITE_ERP_RUNTIME_MODE: 'DISPOSABLE_TEST',
      VITE_SUPABASE_URL: 'http://127.0.0.1:54328',
      VITE_SUPABASE_ANON_KEY: `e30.${anonClaims}.local`,
      VITE_SUPABASE_PUBLISHABLE_KEY: '',
    },
  },
})
