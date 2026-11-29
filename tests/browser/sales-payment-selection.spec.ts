import { expect, test, type Page } from '@playwright/test'

const id = (n: number) => `b0000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const physicalAt = '2026-11-28T06:00:00Z'
const bank = { id: id(150), code: 'BK-UJI', name: 'Rekening Uji', kind: 'BANK' }
const numberOf = (n: number) => `NOTA-UJI-${String(n).padStart(2, '0')}`
const customerOf = (n: number) => `Pelanggan Uji ${n}`
const tokenFor = (n: number, version: string) => (n.toString(16) + version).padStart(32, '0')
const rowsFor = <T,>(rows: T[], offset = 0) => ({
  rows: rows.slice(offset, offset + 25), total: String(rows.length),
  offset, limit: 25, next_offset: rows.length > offset + 25 ? offset + 25 : null,
})

async function openFixture(page: Page, baseURL: string) {
  const app = new URL(baseURL)
  expect(app.hostname).toBe('127.0.0.1')
  const financial = new Map<string, number>()
  const writes: unknown[] = []
  const unexpected: string[] = []
  const user = { id: id(91), email: 'keuangan@example.test', aud: 'authenticated', role: 'authenticated' }
  const claims = Buffer.from(JSON.stringify({ sub: user.id, role: user.role, aud: user.aud, exp: 4102444800 })).toString('base64url')
  const headers = {
    'access-control-allow-origin': app.origin, 'access-control-allow-credentials': 'true',
    'access-control-allow-methods': 'GET,POST,OPTIONS',
    'access-control-allow-headers': 'authorization,apikey,content-type,x-client-info,x-supabase-api-version',
  }
  function header(n: number) {
    const paid = financial.get(id(n)) ?? 0
    return {
      id: id(n), number: numberOf(n), customer_id: id(200 + n), customer_name: customerOf(n),
      location_id: id(160), location_name: 'Gudang Uji', physical_at: physicalAt, due_date: null,
      status: paid ? 'PARTIAL_PAID' : 'POSTED', row_version: paid ? '2' : '1', notes: null,
      payment_terms: null, line_count: '1', qty_pcs: '1', reserved_qty: '0', returned_qty: '0',
      financial: {
        basis: 'CURRENT_NATIVE_DOCUMENT', state: 'ACTIVE_RECEIVABLE', gross_total: '3000000',
        return_total: '0', net_total: '3000000', paid_total: String(paid), open_balance: String(3000000 - paid),
      },
    }
  }
  await page.context().route('**/*', async route => {
    const request = route.request()
    const url = new URL(request.url())
    if (url.origin === app.origin) return route.continue()
    const json = (value: unknown) => route.fulfill({ json: value, headers })
    if (!['http://127.0.0.1:54328', 'https://jxzlajjuuaexiwfjseav.supabase.co'].includes(url.origin)) {
      unexpected.push(url.origin)
      return route.abort()
    }
    if (request.method() === 'OPTIONS') return json({})
    if (url.pathname === '/auth/v1/token') {
      return json({ user, token_type: 'bearer', access_token: `e30.${claims}.local`, refresh_token: 'local', expires_in: 3600 })
    }
    if (url.pathname === '/auth/v1/user') return json(user)
    if (url.pathname === '/rest/v1/rpc/erp_get_my_access_v1') return json({
      allowed: true, profile: {
        id: id(92), auth_user_id: user.id, full_name: 'Keuangan Uji', role_id: id(93),
        role_code: 'STAFF_KEUANGAN', role_name: 'Keuangan', is_active: true, row_version: 1, role_row_version: 1,
      },
      permissions: ['sales.invoice.view', 'finance.ar.view', 'sales.payment.view', 'sales.payment.create', 'sales.payment.post'],
      external_portals: { mandor: 'NOT CONNECTED', laundry: 'NOT CONNECTED', store: 'NOT CONNECTED' },
    })
    const body = request.postDataJSON()
    const query = body?.p_query
    const sources = Array.from({ length: 26 }, (_, i) => header(i + 1))
    if (url.pathname === '/rest/v1/rpc/erp_cp7_get_sales_v1') {
      const selected = sources.find(row => row.id === query.sale_id)
      const rows = sources.filter(row => (row.number + ' ' + row.customer_name).includes(query.q) && (!query.status || row.status === query.status))
      const detail = selected ? { ...selected, review_token: tokenFor(sources.indexOf(selected) + 1, selected.row_version), items: [{
        id: id(309), product_id: id(310), product_sku: 'SKU-UJI', commercial_sku: 'SKU-UJI',
        product_name: 'Celana uji', size_code: '30', brand_name: 'Uji', qty_pcs: '1', notes: null,
        financial: { unit_price: '3000000', discount: '0', line_total: '3000000' },
      }] } : null
      return json({ contract_version: 'cp7.sales-workspace.v1', read_at: physicalAt, read_only: true,
        financial_captured: true, page: rowsFor(rows, query.offset), detail })
    }
    if (url.pathname === '/rest/v1/rpc/erp_cp7_get_sales_cash_v1') {
      const n = sources.findIndex(row => row.id === query.sale_id)
      expect(n).toBeGreaterThanOrEqual(0)
      return json({ contract_version: 'cp7.sales-cash.v1', sale_id: query.sale_id, row_version: sources[n].row_version,
        review_token: tokenFor(n + 1, sources[n].row_version), cash_accounts: rowsFor([bank]),
        payments: { ...rowsFor([]), list: { q: query.payment_q, status: query.payment_status, order: query.payment_order } } })
    }
    if (url.pathname === '/rest/v1/rpc/erp_cp7_save_sale_v1') {
      writes.push(body)
      financial.set(body.p_payload.sale_id, Number(body.p_payload.amount))
      return json({ contract_version: 'cp7.sales-outcome.v1', kind: 'COMMITTED_OUTCOME', action: body.p_action,
        request_id: body.p_request, sale_id: body.p_payload.sale_id, status: 'PARTIAL_PAID',
        row_version: '2', payment_id: id(161), payment_status: 'POSTED' })
    }
    unexpected.push(url.pathname)
    return route.abort()
  })
  await page.goto(app.origin)
  await page.getByLabel('Email akun ERP').fill(user.email)
  await page.getByLabel('Kata sandi').fill('kata-sandi-uji')
  await page.getByRole('button', { name: 'Masuk', exact: true }).click()
  await page.getByRole('button', { name: /^Penjualan [⌄›]/ }).click()
  await page.getByRole('button', { name: '• Pembayaran Pelanggan' }).click()
  await expect(page.getByRole('heading', { name: 'Pembayaran Pelanggan', exact: true })).toBeVisible()
  return { writes, unexpected }
}

const payment = (page: Page) => page.getByRole('region', { name: 'Pembayaran invoice', exact: true })
async function invoice(page: Page, n: number) {
  await page.getByRole('region', { name: 'Daftar invoice' }).getByRole('button', { name: new RegExp(numberOf(n)) }).click()
  await expect(page.getByRole('heading', { name: numberOf(n), exact: true })).toBeVisible()
}
async function startPayment(page: Page) {
  await page.getByRole('button', { name: 'Pembayaran invoice', exact: true }).click()
  await expect(payment(page).getByLabel('Nominal pembayaran pelanggan')).toBeEnabled()
}
async function enterPayment(page: Page, n: number, amount: string) {
  const form = payment(page)
  await form.getByLabel('Nomor pembayaran pelanggan').fill(`PAY-${n}`)
  await form.getByLabel('Nominal pembayaran pelanggan').fill(amount)
  await form.getByRole('button', { name: /BK-UJI/ }).click()
  await form.getByLabel('Referensi pembayaran pelanggan').fill(`BANK-REF-${n}`)
  await form.getByLabel('Pembayaran pelanggan sudah diperiksa').check()
  await expect(form.getByRole('button', { name: 'Catat pembayaran pelanggan' })).toBeEnabled()
}

test('berpindah pelanggan lalu kembali melepaskan isian dan persetujuan pembayaran lama', async ({ page, baseURL }) => {
  const { writes, unexpected } = await openFixture(page, baseURL!)
  await invoice(page, 1)
  await startPayment(page)
  await enterPayment(page, 1, '2000000')
  await invoice(page, 2)
  await invoice(page, 1)
  const old = payment(page)
  const retained = await old.count() ? {
    amount: await old.getByLabel('Nominal pembayaran pelanggan').inputValue(),
    reference: await old.getByLabel('Referensi pembayaran pelanggan').inputValue(),
    reviewed: await old.getByLabel('Pembayaran pelanggan sudah diperiksa').isChecked(),
    canSubmit: await old.getByRole('button', { name: 'Catat pembayaran pelanggan' }).isEnabled(),
  } : null
  expect(retained).toBeNull()
  await invoice(page, 2)
  await startPayment(page)
  await expect(old).toContainText(numberOf(2))
  await expect(old).toContainText(customerOf(2))
  await expect(old.getByLabel('Nominal pembayaran pelanggan')).toHaveValue('')
  await expect(old.getByLabel('Referensi pembayaran pelanggan')).toHaveValue('')
  await expect(old.getByLabel('Nomor pembayaran pelanggan')).toHaveValue('')
  await expect(old.getByRole('button', { name: /BK-UJI/ })).toHaveAttribute('aria-pressed', 'false')
  await expect(old.getByLabel('Pembayaran pelanggan sudah diperiksa')).not.toBeChecked()
  await expect(old.getByRole('button', { name: 'Catat pembayaran pelanggan' })).toBeDisabled()
  expect(writes).toHaveLength(0)
  expect(unexpected).toEqual([])
})

test('pencarian kosong dan halaman berikutnya menutup formulir pembayaran dari daftar lama', async ({ page, baseURL }) => {
  const { writes, unexpected } = await openFixture(page, baseURL!)
  await invoice(page, 1)
  await startPayment(page)
  await enterPayment(page, 1, '2000000')
  await page.getByLabel('Cari invoice').fill('tidak ketemu')
  await page.getByRole('button', { name: 'Cari invoice', exact: true }).click()
  await expect(page.getByText('Belum ada invoice sesuai pencarian.')).toBeVisible()
  await expect(payment(page)).toHaveCount(0)
  await page.getByLabel('Cari invoice').fill('')
  await page.getByRole('button', { name: 'Cari invoice', exact: true }).click()
  await invoice(page, 1)
  await startPayment(page)
  await enterPayment(page, 1, '2000000')
  await page.getByRole('button', { name: 'Invoice berikutnya' }).click()
  await expect(page.getByRole('button', { name: new RegExp(numberOf(26)) })).toBeVisible()
  await expect(payment(page)).toHaveCount(0)
  await expect(page.getByRole('button', { name: 'Pembayaran invoice', exact: true })).toHaveCount(0)
  expect(writes).toHaveLength(0)
  expect(unexpected).toEqual([])
})

test('pembayaran menyebut tujuan dan bisa ditelusuri dari piutang ke nota yang sama', async ({ page, baseURL }) => {
  const { writes, unexpected } = await openFixture(page, baseURL!)
  await invoice(page, 1)
  await startPayment(page)
  await enterPayment(page, 1, '2000000')
  await invoice(page, 2)
  await startPayment(page)
  await enterPayment(page, 2, '100000')
  const review = payment(page).getByLabel('Tujuan pembayaran')
  await expect(review).toContainText(customerOf(2))
  await expect(review).toContainText(numberOf(2))
  await expect(review).toContainText('Rp100.000')
  await expect(review).toContainText(bank.name)
  await expect(review).toContainText('BANK-REF-2')
  await payment(page).getByRole('button', { name: 'Catat pembayaran pelanggan' }).click()
  await expect(payment(page)).toHaveCount(0)
  expect(writes).toHaveLength(1)
  expect(writes[0]).toMatchObject({ p_action: 'PAYMENT', p_expected: '1', p_payload: {
    sale_id: id(2), amount: '100000', payment_number: 'PAY-2', reference_number: 'BANK-REF-2',
    cash_account_id: bank.id, review_token: tokenFor(2, '1'),
  } })
  await page.getByRole('button', { name: /^Keuangan [⌄›]/ }).click()
  await page.getByRole('button', { name: '• Piutang Pelanggan' }).click()
  await page.getByLabel('Cari sumber piutang').fill(numberOf(2))
  await page.getByRole('button', { name: 'Cari piutang', exact: true }).click()
  const receivables = page.getByRole('region', { name: 'Daftar sumber piutang' })
  await expect(receivables).toContainText('Total 1 dokumen')
  await receivables.getByRole('button', { name: new RegExp(numberOf(2) + ' ' + customerOf(2)) }).click()
  const detail = page.getByRole('complementary', { name: 'Rincian sumber piutang' })
  await expect(detail).toContainText('Rp100.000')
  await expect(detail).toContainText('Rp2.900.000')
  await receivables.getByRole('button', { name: 'Buka invoice ' + numberOf(2) }).click()
  const sale = page.getByRole('complementary', { name: 'Rincian invoice' })
  await expect(sale.getByRole('heading', { name: numberOf(2) })).toBeVisible()
  await expect(sale).toContainText(customerOf(2))
  await expect(sale).toContainText('Rp2.900.000')
  expect(unexpected).toEqual([])
})
