;; Rental Automation Contract
;; Manages rental agreements with automatic access control and payment enforcement

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-payment-overdue (err u105))
(define-constant err-lease-expired (err u106))
(define-constant err-lease-active (err u107))
(define-constant err-insufficient-deposit (err u108))
(define-constant err-invalid-date (err u109))
(define-constant err-dispute-exists (err u110))

(define-constant late-fee-percentage u5) ;; 5% late fee
(define-constant grace-period-blocks u144) ;; ~1 day

;; Data Variables
(define-data-var agreement-nonce uint u0)
(define-data-var payment-nonce uint u0)
(define-data-var dispute-nonce uint u0)
(define-data-var maintenance-nonce uint u0)

;; Data Maps
(define-map rental-agreements
  uint
  {
    landlord: principal,
    tenant: principal,
    property-id: (string-ascii 50),
    monthly-rent: uint,
    security-deposit: uint,
    lease-start: uint,
    lease-end: uint,
    status: (string-ascii 20),
    access-enabled: bool,
    created-at: uint
  }
)

(define-map payments
  uint
  {
    agreement-id: uint,
    amount: uint,
    due-date: uint,
    paid-date: (optional uint),
    late-fee: uint,
    status: (string-ascii 20)
  }
)

(define-map deposits
  uint
  {
    amount: uint,
    held-by: principal,
    released: bool,
    deductions: uint
  }
)

(define-map disputes
  uint
  {
    agreement-id: uint,
    filed-by: principal,
    reason: (string-ascii 200),
    status: (string-ascii 20),
    filed-at: uint,
    resolved-at: (optional uint)
  }
)

(define-map maintenance-requests
  uint
  {
    agreement-id: uint,
    description: (string-ascii 200),
    priority: (string-ascii 10),
    status: (string-ascii 20),
    requested-at: uint,
    resolved-at: (optional uint)
  }
)

(define-map access-logs
  { agreement-id: uint, timestamp: uint }
  {
    tenant: principal,
    access-granted: bool
  }
)

;; Read-only functions
(define-read-only (get-rental-agreement (agreement-id uint))
  (map-get? rental-agreements agreement-id)
)

(define-read-only (get-payment (payment-id uint))
  (map-get? payments payment-id)
)

(define-read-only (get-deposit (agreement-id uint))
  (map-get? deposits agreement-id)
)

(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes dispute-id)
)

(define-read-only (get-maintenance-request (request-id uint))
  (map-get? maintenance-requests request-id)
)

(define-read-only (check-access (agreement-id uint))
  (match (map-get? rental-agreements agreement-id)
    agreement
    (ok {
      access-enabled: (get access-enabled agreement),
      lease-active: (and (<= (get lease-start agreement) block-height)
                        (>= (get lease-end agreement) block-height)),
      status: (get status agreement)
    })
    err-not-found
  )
)

(define-read-only (calculate-late-fee (rent-amount uint))
  (/ (* rent-amount late-fee-percentage) u100)
)

;; Public functions

;; Create rental agreement
(define-public (create-rental-agreement 
    (tenant principal)
    (property-id (string-ascii 50))
    (monthly-rent uint)
    (security-deposit uint)
    (lease-start uint)
    (lease-end uint))
  (let
    (
      (agreement-id (+ (var-get agreement-nonce) u1))
    )
    (asserts! (> monthly-rent u0) err-invalid-amount)
    (asserts! (>= security-deposit monthly-rent) err-insufficient-deposit)
    (asserts! (< lease-start lease-end) err-invalid-date)
    (asserts! (> lease-start block-height) err-invalid-date)
    
    ;; Transfer security deposit from tenant
    (try! (stx-transfer? security-deposit tenant (as-contract tx-sender)))
    
    ;; Create rental agreement
    (map-set rental-agreements agreement-id {
      landlord: tx-sender,
      tenant: tenant,
      property-id: property-id,
      monthly-rent: monthly-rent,
      security-deposit: security-deposit,
      lease-start: lease-start,
      lease-end: lease-end,
      status: "active",
      access-enabled: true,
      created-at: block-height
    })
    
    ;; Record deposit
    (map-set deposits agreement-id {
      amount: security-deposit,
      held-by: (as-contract tx-sender),
      released: false,
      deductions: u0
    })
    
    (var-set agreement-nonce agreement-id)
    (ok agreement-id)
  )
)

;; Make rent payment
(define-public (pay-rent (agreement-id uint) (payment-amount uint))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
      (payment-id (+ (var-get payment-nonce) u1))
      (expected-rent (get monthly-rent agreement))
    )
    (asserts! (is-eq tx-sender (get tenant agreement)) err-unauthorized)
    (asserts! (is-eq (get status agreement) "active") err-lease-expired)
    (asserts! (>= payment-amount expected-rent) err-invalid-amount)
    
    ;; Transfer payment to landlord
    (try! (stx-transfer? payment-amount tx-sender (get landlord agreement)))
    
    ;; Record payment
    (map-set payments payment-id {
      agreement-id: agreement-id,
      amount: payment-amount,
      due-date: block-height,
      paid-date: (some block-height),
      late-fee: u0,
      status: "paid"
    })
    
    ;; Ensure access is enabled
    (map-set rental-agreements agreement-id
      (merge agreement { access-enabled: true })
    )
    
    (var-set payment-nonce payment-id)
    (ok payment-id)
  )
)

;; Disable access for late payment
(define-public (disable-access-for-late-payment (agreement-id uint))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get landlord agreement)) err-unauthorized)
    (asserts! (is-eq (get status agreement) "active") err-lease-expired)
    
    ;; Disable access
    (ok (map-set rental-agreements agreement-id
      (merge agreement { access-enabled: false })
    ))
  )
)

;; File dispute
(define-public (file-dispute (agreement-id uint) (reason (string-ascii 200)))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
      (dispute-id (+ (var-get dispute-nonce) u1))
    )
    (asserts! (or (is-eq tx-sender (get landlord agreement))
                  (is-eq tx-sender (get tenant agreement)))
              err-unauthorized)
    
    (map-set disputes dispute-id {
      agreement-id: agreement-id,
      filed-by: tx-sender,
      reason: reason,
      status: "pending",
      filed-at: block-height,
      resolved-at: none
    })
    
    (var-set dispute-nonce dispute-id)
    (ok dispute-id)
  )
)

;; Request maintenance
(define-public (request-maintenance 
    (agreement-id uint)
    (description (string-ascii 200))
    (priority (string-ascii 10)))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
      (request-id (+ (var-get maintenance-nonce) u1))
    )
    (asserts! (is-eq tx-sender (get tenant agreement)) err-unauthorized)
    
    (map-set maintenance-requests request-id {
      agreement-id: agreement-id,
      description: description,
      priority: priority,
      status: "pending",
      requested-at: block-height,
      resolved-at: none
    })
    
    (var-set maintenance-nonce request-id)
    (ok request-id)
  )
)

;; Resolve maintenance request
(define-public (resolve-maintenance (request-id uint))
  (let
    (
      (request (unwrap! (map-get? maintenance-requests request-id) err-not-found))
      (agreement (unwrap! (map-get? rental-agreements (get agreement-id request)) err-not-found))
    )
    (asserts! (is-eq tx-sender (get landlord agreement)) err-unauthorized)
    
    (ok (map-set maintenance-requests request-id
      (merge request {
        status: "resolved",
        resolved-at: (some block-height)
      })
    ))
  )
)

;; Terminate lease
(define-public (terminate-lease (agreement-id uint) (deduction-amount uint))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
      (deposit-info (unwrap! (map-get? deposits agreement-id) err-not-found))
      (refund-amount (- (get amount deposit-info) deduction-amount))
    )
    (asserts! (is-eq tx-sender (get landlord agreement)) err-unauthorized)
    (asserts! (is-eq (get status agreement) "active") err-lease-expired)
    (asserts! (<= deduction-amount (get amount deposit-info)) err-invalid-amount)
    
    ;; Update agreement status
    (map-set rental-agreements agreement-id
      (merge agreement {
        status: "terminated",
        access-enabled: false
      })
    )
    
    ;; Refund deposit minus deductions
    (try! (as-contract (stx-transfer? refund-amount tx-sender (get tenant agreement))))
    
    ;; Transfer deductions to landlord
    (if (> deduction-amount u0)
      (try! (as-contract (stx-transfer? deduction-amount tx-sender (get landlord agreement))))
      true
    )
    
    ;; Update deposit record
    (map-set deposits agreement-id
      (merge deposit-info {
        released: true,
        deductions: deduction-amount
      })
    )
    
    (ok true)
  )
)

;; Log access attempt
(define-public (log-access (agreement-id uint))
  (let
    (
      (agreement (unwrap! (map-get? rental-agreements agreement-id) err-not-found))
    )
    (asserts! (is-eq tx-sender (get tenant agreement)) err-unauthorized)
    
    (ok (map-set access-logs
      { agreement-id: agreement-id, timestamp: block-height }
      {
        tenant: tx-sender,
        access-granted: (get access-enabled agreement)
      }
    ))
  )
)

