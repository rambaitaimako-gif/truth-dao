;; TruthDAO Whistleblower Fund Contract
;; A decentralized anti-corruption fund for incentivizing whistleblowers

;; Error constants
(define-constant ERR-NOT-AUTHORIZED (err u1000))
(define-constant ERR-REPORT-NOT-FOUND (err u1001))
(define-constant ERR-INSUFFICIENT-STAKE (err u1002))
(define-constant ERR-INVALID-SEVERITY (err u1003))
(define-constant ERR-ALREADY-VALIDATED (err u1004))
(define-constant ERR-NOT-VALIDATOR (err u1005))
(define-constant ERR-INSUFFICIENT-POOL (err u1006))
(define-constant ERR-VALIDATION-PERIOD-OVER (err u1007))
(define-constant ERR-REWARD-ALREADY-CLAIMED (err u1008))
(define-constant ERR-INVALID-AMOUNT (err u1009))
(define-constant ERR-REPORT-ALREADY-EXISTS (err u1010))

;; Contract constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant MINIMUM-STAKE u1000000) ;; 1 STX minimum stake
(define-constant VALIDATION-PERIOD u144) ;; 144 blocks (~24 hours)
(define-constant MIN-VALIDATORS u3)
(define-constant VALIDATOR-STAKE u5000000) ;; 5 STX to become validator

;; Report status constants
(define-constant STATUS-PENDING u0)
(define-constant STATUS-VERIFIED u1)
(define-constant STATUS-REJECTED u2)
(define-constant STATUS-EXPIRED u3)

;; Data structures

;; Report data structure
(define-map reports
  { report-id: uint }
  {
    submitter: principal,
    evidence-hash: (string-ascii 64),
    severity: uint, ;; 1-5 scale
    stake-amount: uint,
    submission-height: uint,
    status: uint,
    reward-amount: uint,
    validator-count: uint,
    positive-votes: uint,
    reward-claimed: bool
  }
)

;; Validator votes tracking
(define-map validator-votes
  { report-id: uint, validator: principal }
  { vote: bool, vote-height: uint }
)

;; User data structure for reputation and stakes
(define-map users
  { user: principal }
  {
    total-reports: uint,
    verified-reports: uint,
    validator-stake: uint,
    is-validator: bool,
    reputation-score: uint
  }
)

;; Pool contributors tracking
(define-map contributors
  { contributor: principal }
  {
    total-contributed: uint,
    contribution-height: uint,
    withdrawable-amount: uint
  }
)

;; Data variables
(define-data-var next-report-id uint u1)
(define-data-var total-pool-balance uint u0)
(define-data-var total-rewards-paid uint u0)
(define-data-var contract-paused bool false)
(define-data-var validator-count uint u0)

;; Helper functions

(define-private (min (a uint) (b uint))
  (if (<= a b) a b)
)

;; Administrative functions

(define-public (set-contract-pause (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (ok (var-set contract-paused paused))
  )
)

(define-read-only (is-contract-paused)
  (var-get contract-paused)
)

;; Pool management functions

(define-public (contribute-to-pool (amount uint))
  (let (
    (current-contribution (default-to
      { total-contributed: u0, contribution-height: u0, withdrawable-amount: u0 }
      (map-get? contributors { contributor: tx-sender })
    ))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update contributor record
    (map-set contributors
      { contributor: tx-sender }
      {
        total-contributed: (+ (get total-contributed current-contribution) amount),
        contribution-height: stacks-block-height,
        withdrawable-amount: (+ (get withdrawable-amount current-contribution) amount)
      }
    )
    
    ;; Update pool balance
    (var-set total-pool-balance (+ (var-get total-pool-balance) amount))
    (ok true)
  )
)

(define-public (withdraw-contribution (amount uint))
  (let (
    (contribution-data (unwrap! (map-get? contributors { contributor: tx-sender }) ERR-NOT-AUTHORIZED))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (<= amount (get withdrawable-amount contribution-data)) ERR-INSUFFICIENT-POOL)
    (asserts! (>= (- stacks-block-height (get contribution-height contribution-data)) u1008) ERR-NOT-AUTHORIZED) ;; 1 week lock period
    
    ;; Transfer STX back to contributor
    (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
    
    ;; Update contributor record
    (map-set contributors
      { contributor: tx-sender }
      (merge contribution-data {
        withdrawable-amount: (- (get withdrawable-amount contribution-data) amount)
      })
    )
    
    ;; Update pool balance
    (var-set total-pool-balance (- (var-get total-pool-balance) amount))
    (ok true)
  )
)

;; Validator management

(define-public (become-validator)
  (let (
    (user-data (default-to
      { total-reports: u0, verified-reports: u0, validator-stake: u0, is-validator: false, reputation-score: u0 }
      (map-get? users { user: tx-sender })
    ))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get is-validator user-data)) ERR-ALREADY-VALIDATED)
    
    ;; Transfer stake to contract
    (try! (stx-transfer? VALIDATOR-STAKE tx-sender (as-contract tx-sender)))
    
    ;; Update user record
    (map-set users
      { user: tx-sender }
      (merge user-data {
        validator-stake: VALIDATOR-STAKE,
        is-validator: true
      })
    )
    
    (var-set validator-count (+ (var-get validator-count) u1))
    (ok true)
  )
)

(define-public (quit-validator)
  (let (
    (user-data (unwrap! (map-get? users { user: tx-sender }) ERR-NOT-AUTHORIZED))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (get is-validator user-data) ERR-NOT-VALIDATOR)
    
    ;; Return stake to validator
    (try! (as-contract (stx-transfer? (get validator-stake user-data) tx-sender tx-sender)))
    
    ;; Update user record
    (map-set users
      { user: tx-sender }
      (merge user-data {
        validator-stake: u0,
        is-validator: false
      })
    )
    
    (var-set validator-count (- (var-get validator-count) u1))
    (ok true)
  )
)

;; Report management functions

(define-public (submit-report (evidence-hash (string-ascii 64)) (severity uint) (stake-amount uint))
  (let (
    (report-id (var-get next-report-id))
    (user-data (default-to
      { total-reports: u0, verified-reports: u0, validator-stake: u0, is-validator: false, reputation-score: u0 }
      (map-get? users { user: tx-sender })
    ))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (>= stake-amount MINIMUM-STAKE) ERR-INSUFFICIENT-STAKE)
    (asserts! (and (>= severity u1) (<= severity u5)) ERR-INVALID-SEVERITY)
    (asserts! (is-none (map-get? reports { report-id: report-id })) ERR-REPORT-ALREADY-EXISTS)
    
    ;; Transfer stake to contract
    (try! (stx-transfer? stake-amount tx-sender (as-contract tx-sender)))
    
    ;; Create report record
    (map-set reports
      { report-id: report-id }
      {
        submitter: tx-sender,
        evidence-hash: evidence-hash,
        severity: severity,
        stake-amount: stake-amount,
        submission-height: stacks-block-height,
        status: STATUS-PENDING,
        reward-amount: u0,
        validator-count: u0,
        positive-votes: u0,
        reward-claimed: false
      }
    )
    
    ;; Update user statistics
    (map-set users
      { user: tx-sender }
      (merge user-data {
        total-reports: (+ (get total-reports user-data) u1)
      })
    )
    
    ;; Increment report ID for next submission
    (var-set next-report-id (+ report-id u1))
    (ok report-id)
  )
)

(define-public (validate-report (report-id uint) (vote bool))
  (let (
    (report-data (unwrap! (map-get? reports { report-id: report-id }) ERR-REPORT-NOT-FOUND))
    (validator-data (unwrap! (map-get? users { user: tx-sender }) ERR-NOT-VALIDATOR))
    (existing-vote (map-get? validator-votes { report-id: report-id, validator: tx-sender }))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (get is-validator validator-data) ERR-NOT-VALIDATOR)
    (asserts! (is-eq (get status report-data) STATUS-PENDING) ERR-ALREADY-VALIDATED)
    (asserts! (<= (- stacks-block-height (get submission-height report-data)) VALIDATION-PERIOD) ERR-VALIDATION-PERIOD-OVER)
    (asserts! (is-none existing-vote) ERR-ALREADY-VALIDATED)
    
    ;; Record validator vote
    (map-set validator-votes
      { report-id: report-id, validator: tx-sender }
      { vote: vote, vote-height: stacks-block-height }
    )
    
    ;; Update report with vote
    (let (
      (new-validator-count (+ (get validator-count report-data) u1))
      (new-positive-votes (if vote (+ (get positive-votes report-data) u1) (get positive-votes report-data)))
    )
      (map-set reports
        { report-id: report-id }
        (merge report-data {
          validator-count: new-validator-count,
          positive-votes: new-positive-votes
        })
      )
      
      ;; Check if we have enough votes to finalize
      (if (>= new-validator-count MIN-VALIDATORS)
        (finalize-report report-id)
        (ok true)
      )
    )
  )
)

(define-private (finalize-report (report-id uint))
  (let (
    (report-data (unwrap! (map-get? reports { report-id: report-id }) ERR-REPORT-NOT-FOUND))
    (required-votes (/ (* (get validator-count report-data) u2) u3)) ;; 2/3 majority
    (is-verified (>= (get positive-votes report-data) required-votes))
  )
    (if is-verified
      (let (
        (reward-amount (calculate-reward (get severity report-data) (get stake-amount report-data)))
      )
        ;; Mark as verified and set reward
        (map-set reports
          { report-id: report-id }
          (merge report-data {
            status: STATUS-VERIFIED,
            reward-amount: reward-amount
          })
        )
        
        ;; Update submitter reputation
        (update-user-reputation (get submitter report-data) true)
        (ok true)
      )
      ;; Mark as rejected and return stake
      (begin
        (map-set reports
          { report-id: report-id }
          (merge report-data { status: STATUS-REJECTED })
        )
        
        ;; Return stake to submitter
        (try! (as-contract (stx-transfer? (get stake-amount report-data) tx-sender (get submitter report-data))))
        
        ;; Update submitter reputation
        (update-user-reputation (get submitter report-data) false)
        (ok true)
      )
    )
  )
)

(define-private (calculate-reward (severity uint) (stake-amount uint))
  (let (
    (base-multiplier (if (is-eq severity u1) u2
                    (if (is-eq severity u2) u3
                    (if (is-eq severity u3) u5
                    (if (is-eq severity u4) u8
                    u10)))))
    (pool-share (/ (var-get total-pool-balance) u100)) ;; 1% of pool per report
  )
    (min (* stake-amount base-multiplier) (* pool-share severity))
  )
)

(define-private (update-user-reputation (user principal) (success bool))
  (let (
    (user-data (default-to
      { total-reports: u0, verified-reports: u0, validator-stake: u0, is-validator: false, reputation-score: u0 }
      (map-get? users { user: user })
    ))
  )
    (map-set users
      { user: user }
      (merge user-data {
        verified-reports: (if success (+ (get verified-reports user-data) u1) (get verified-reports user-data)),
        reputation-score: (if success
          (+ (get reputation-score user-data) u10)
          (if (> (get reputation-score user-data) u5) (- (get reputation-score user-data) u5) u0)
        )
      })
    )
  )
)

(define-public (claim-reward (report-id uint))
  (let (
    (report-data (unwrap! (map-get? reports { report-id: report-id }) ERR-REPORT-NOT-FOUND))
  )
    (asserts! (not (is-contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq tx-sender (get submitter report-data)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status report-data) STATUS-VERIFIED) ERR-NOT-AUTHORIZED)
    (asserts! (not (get reward-claimed report-data)) ERR-REWARD-ALREADY-CLAIMED)
    (asserts! (> (get reward-amount report-data) u0) ERR-INSUFFICIENT-POOL)
    
    ;; Transfer reward to submitter
    (try! (as-contract (stx-transfer? (get reward-amount report-data) tx-sender (get submitter report-data))))
    
    ;; Mark reward as claimed
    (map-set reports
      { report-id: report-id }
      (merge report-data { reward-claimed: true })
    )
    
    ;; Update total rewards paid
    (var-set total-rewards-paid (+ (var-get total-rewards-paid) (get reward-amount report-data)))
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-report (report-id uint))
  (map-get? reports { report-id: report-id })
)

(define-read-only (get-user-data (user principal))
  (map-get? users { user: user })
)

(define-read-only (get-validator-vote (report-id uint) (validator principal))
  (map-get? validator-votes { report-id: report-id, validator: validator })
)

(define-read-only (get-contributor-data (contributor principal))
  (map-get? contributors { contributor: contributor })
)

(define-read-only (get-pool-balance)
  (var-get total-pool-balance)
)

(define-read-only (get-next-report-id)
  (var-get next-report-id)
)

(define-read-only (get-total-rewards-paid)
  (var-get total-rewards-paid)
)

(define-read-only (get-validator-count)
  (var-get validator-count)
)

(define-read-only (is-user-validator (user principal))
  (match (map-get? users { user: user })
    user-data (get is-validator user-data)
    false
  )
)

(define-read-only (get-user-reputation (user principal))
  (match (map-get? users { user: user })
    user-data (get reputation-score user-data)
    u0
  )
)

;; title: whistleblower-fund
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

