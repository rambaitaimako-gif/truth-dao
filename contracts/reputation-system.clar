;; TruthDAO Reputation System Contract
;; Manages user reputation, trust scores, and validation authority

;; Error constants
(define-constant ERR-NOT-AUTHORIZED (err u2000))
(define-constant ERR-USER-NOT-FOUND (err u2001))
(define-constant ERR-INSUFFICIENT-REPUTATION (err u2002))
(define-constant ERR-INVALID-RATING (err u2003))
(define-constant ERR-SELF-RATING-NOT-ALLOWED (err u2004))
(define-constant ERR-ALREADY-RATED (err u2005))
(define-constant ERR-REPUTATION-LOCKED (err u2007))
(define-constant ERR-COOLDOWN-ACTIVE (err u2009))

;; Contract constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant MAX-REPUTATION u1000)
(define-constant MIN-VALIDATOR-REPUTATION u50)
(define-constant RATING-COOLDOWN u144) ;; 144 blocks (~24 hours)
(define-constant BOOST-COST u100000) ;; 0.1 STX to boost reputation

;; Reputation tier constants
(define-constant TIER-NOVICE u0)
(define-constant TIER-TRUSTED u1)
(define-constant TIER-EXPERT u2)
(define-constant TIER-MASTER u3)

;; Rating constants
(define-constant RATING-NEGATIVE u0)
(define-constant RATING-NEUTRAL u1)
(define-constant RATING-POSITIVE u2)

;; Data structures

;; User reputation profile
(define-map user-profiles
  { user: principal }
  {
    reputation-score: uint,
    total-ratings-received: uint,
    positive-ratings: uint,
    negative-ratings: uint,
    neutral-ratings: uint,
    last-activity: uint,
    reputation-tier: uint,
    trust-multiplier: uint,
    is-reputation-locked: bool,
    verification-level: uint,
    total-boosts-purchased: uint
  }
)

;; Peer rating system
(define-map peer-ratings
  { rater: principal, ratee: principal }
  {
    rating: uint,
    rating-height: uint,
    comment-hash: (optional (string-ascii 64)),
    weight: uint
  }
)

;; Validator performance tracking
(define-map validator-performance
  { validator: principal }
  {
    total-validations: uint,
    correct-validations: uint,
    accuracy-rate: uint,
    last-validation: uint,
    consecutive-correct: uint,
    streak-bonus: uint,
    penalties: uint
  }
)

;; Data variables
(define-data-var total-users uint u0)
(define-data-var total-ratings uint u0)
(define-data-var reputation-pool uint u0)
(define-data-var contract-paused bool false)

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

;; User profile management

(define-public (initialize-user-profile)
  (let (
    (existing-profile (map-get? user-profiles { user: tx-sender }))
  )
    (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (is-none existing-profile) ERR-NOT-AUTHORIZED)
    
    (map-set user-profiles
      { user: tx-sender }
      {
        reputation-score: u0,
        total-ratings-received: u0,
        positive-ratings: u0,
        negative-ratings: u0,
        neutral-ratings: u0,
        last-activity: stacks-block-height,
        reputation-tier: TIER-NOVICE,
        trust-multiplier: u100,
        is-reputation-locked: false,
        verification-level: u0,
        total-boosts-purchased: u0
      }
    )
    
    (var-set total-users (+ (var-get total-users) u1))
    (ok true)
  )
)

(define-public (update-verification-level (level uint))
  (let (
    (profile (unwrap! (map-get? user-profiles { user: tx-sender }) ERR-USER-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (<= level u3) ERR-INVALID-RATING)
    (asserts! (> level (get verification-level profile)) ERR-NOT-AUTHORIZED)
    
    (map-set user-profiles
      { user: tx-sender }
      (merge profile {
        verification-level: level,
        reputation-score: (+ (get reputation-score profile) (* level u5)),
        last-activity: stacks-block-height
      })
    )
    
    (update-reputation-tier tx-sender)
    (ok true)
  )
)

(define-public (purchase-reputation-boost)
  (let (
    (profile (unwrap! (map-get? user-profiles { user: tx-sender }) ERR-USER-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get is-reputation-locked profile)) ERR-REPUTATION-LOCKED)
    
    (try! (stx-transfer? BOOST-COST tx-sender (as-contract tx-sender)))
    
    (var-set reputation-pool (+ (var-get reputation-pool) BOOST-COST))
    
    (let (
      (boost-amount (if (< (get total-boosts-purchased profile) u5) u3
                   (if (< (get total-boosts-purchased profile) u10) u2 u1)))
    )
      (map-set user-profiles
        { user: tx-sender }
        (merge profile {
          reputation-score: (min (+ (get reputation-score profile) boost-amount) MAX-REPUTATION),
          total-boosts-purchased: (+ (get total-boosts-purchased profile) u1),
          last-activity: stacks-block-height
        })
      )
      
      (update-reputation-tier tx-sender)
      (ok boost-amount)
    )
  )
)

;; Peer rating system

(define-public (rate-user (ratee principal) (rating uint) (comment-hash (optional (string-ascii 64))))
  (let (
    (rater-profile (unwrap! (map-get? user-profiles { user: tx-sender }) ERR-USER-NOT-FOUND))
    (ratee-profile (unwrap! (map-get? user-profiles { user: ratee }) ERR-USER-NOT-FOUND))
    (existing-rating (map-get? peer-ratings { rater: tx-sender, ratee: ratee }))
  )
    (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq tx-sender ratee)) ERR-SELF-RATING-NOT-ALLOWED)
    (asserts! (<= rating u2) ERR-INVALID-RATING)
    (asserts! (>= (get reputation-score rater-profile) u5) ERR-INSUFFICIENT-REPUTATION)
    (asserts! (is-none existing-rating) ERR-ALREADY-RATED)
    
    (asserts! (>= (- stacks-block-height (get last-activity rater-profile)) RATING-COOLDOWN) ERR-COOLDOWN-ACTIVE)
    
    (let (
      (rating-weight (calculate-rating-weight (get reputation-score rater-profile)))
    )
      (map-set peer-ratings
        { rater: tx-sender, ratee: ratee }
        {
          rating: rating,
          rating-height: stacks-block-height,
          comment-hash: comment-hash,
          weight: rating-weight
        }
      )
      
      (update-user-rating-stats ratee rating rating-weight)
      
      (map-set user-profiles
        { user: tx-sender }
        (merge rater-profile { last-activity: stacks-block-height })
      )
      
      (var-set total-ratings (+ (var-get total-ratings) u1))
      (ok true)
    )
  )
)

(define-private (calculate-rating-weight (rater-reputation uint))
  (if (<= rater-reputation u10) u1
  (if (<= rater-reputation u50) u2
  (if (<= rater-reputation u100) u3 u5)))
)

(define-private (update-user-rating-stats (user principal) (rating uint) (weight uint))
  (let (
    (profile (unwrap-panic (map-get? user-profiles { user: user })))
    (reputation-change (calculate-reputation-change rating weight))
  )
    (map-set user-profiles
      { user: user }
      (merge profile {
        total-ratings-received: (+ (get total-ratings-received profile) u1),
        positive-ratings: (if (is-eq rating RATING-POSITIVE)
                         (+ (get positive-ratings profile) u1)
                         (get positive-ratings profile)),
        neutral-ratings: (if (is-eq rating RATING-NEUTRAL)
                        (+ (get neutral-ratings profile) u1)
                        (get neutral-ratings profile)),
        negative-ratings: (if (is-eq rating RATING-NEGATIVE)
                         (+ (get negative-ratings profile) u1)
                         (get negative-ratings profile)),
        reputation-score: (calculate-new-reputation (get reputation-score profile) reputation-change),
        last-activity: stacks-block-height
      })
    )
    (update-reputation-tier user)
  )
)

(define-private (calculate-reputation-change (rating uint) (weight uint))
  (if (is-eq rating RATING-POSITIVE) (to-int (* u2 weight))
  (if (is-eq rating RATING-NEUTRAL) 0 (- 0 (to-int weight))))
)

(define-private (calculate-new-reputation (current-reputation uint) (change int))
  (if (> change 0)
    (min (+ current-reputation (to-uint change)) MAX-REPUTATION)
    (if (>= current-reputation (to-uint (- change)))
      (- current-reputation (to-uint (- change)))
      u0
    )
  )
)

;; Validator performance tracking

(define-public (record-validation-result (validator principal) (correct bool))
  (let (
    (performance (default-to
      { total-validations: u0, correct-validations: u0, accuracy-rate: u0,
        last-validation: u0, consecutive-correct: u0, streak-bonus: u0, penalties: u0 }
      (map-get? validator-performance { validator: validator })
    ))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    
    (let (
      (new-total (+ (get total-validations performance) u1))
      (new-correct (if correct (+ (get correct-validations performance) u1)
                              (get correct-validations performance)))
      (new-streak (if correct (+ (get consecutive-correct performance) u1) u0))
      (new-penalties (if correct (get penalties performance)
                               (+ (get penalties performance) u1)))
    )
      (map-set validator-performance
        { validator: validator }
        {
          total-validations: new-total,
          correct-validations: new-correct,
          accuracy-rate: (/ (* new-correct u100) new-total),
          last-validation: stacks-block-height,
          consecutive-correct: new-streak,
          streak-bonus: (calculate-streak-bonus new-streak),
          penalties: new-penalties
        }
      )
      
      (if correct
        (award-validation-reputation validator new-streak)
        (penalize-validation-reputation validator)
      )
      
      (ok true)
    )
  )
)

(define-private (calculate-streak-bonus (streak uint))
  (if (>= streak u10) u5
  (if (>= streak u5) u3
  (if (>= streak u3) u1 u0)))
)

(define-private (award-validation-reputation (validator principal) (streak uint))
  (let (
    (profile (unwrap-panic (map-get? user-profiles { user: validator })))
    (base-reward u1)
    (streak-multiplier (if (>= streak u10) u3
                      (if (>= streak u5) u2 u1)))
    (total-reward (* base-reward streak-multiplier))
  )
    (map-set user-profiles
      { user: validator }
      (merge profile {
        reputation-score: (min (+ (get reputation-score profile) total-reward) MAX-REPUTATION),
        last-activity: stacks-block-height
      })
    )
    (update-reputation-tier validator)
  )
)

(define-private (penalize-validation-reputation (validator principal))
  (let (
    (profile (unwrap-panic (map-get? user-profiles { user: validator })))
    (penalty u2)
  )
    (map-set user-profiles
      { user: validator }
      (merge profile {
        reputation-score: (if (>= (get reputation-score profile) penalty)
                         (- (get reputation-score profile) penalty)
                         u0),
        last-activity: stacks-block-height
      })
    )
    (update-reputation-tier validator)
  )
)

;; Reputation tier management

(define-private (update-reputation-tier (user principal))
  (let (
    (profile (unwrap-panic (map-get? user-profiles { user: user })))
    (current-rep (get reputation-score profile))
    (new-tier (if (<= current-rep u10) TIER-NOVICE
              (if (<= current-rep u50) TIER-TRUSTED
              (if (<= current-rep u100) TIER-EXPERT TIER-MASTER))))
    (new-multiplier (if (is-eq new-tier TIER-NOVICE) u50
                   (if (is-eq new-tier TIER-TRUSTED) u100
                   (if (is-eq new-tier TIER-EXPERT) u150 u200))))
  )
    (map-set user-profiles
      { user: user }
      (merge profile {
        reputation-tier: new-tier,
        trust-multiplier: new-multiplier
      })
    )
  )
)

;; Read-only functions

(define-read-only (get-user-profile (user principal))
  (map-get? user-profiles { user: user })
)

(define-read-only (get-peer-rating (rater principal) (ratee principal))
  (map-get? peer-ratings { rater: rater, ratee: ratee })
)

(define-read-only (get-validator-performance (validator principal))
  (map-get? validator-performance { validator: validator })
)

(define-read-only (is-qualified-validator (user principal))
  (match (map-get? user-profiles { user: user })
    profile (>= (get reputation-score profile) MIN-VALIDATOR-REPUTATION)
    false
  )
)

(define-read-only (get-reputation-tier-name (tier uint))
  (if (is-eq tier TIER-NOVICE) "Novice"
  (if (is-eq tier TIER-TRUSTED) "Trusted"
  (if (is-eq tier TIER-EXPERT) "Expert" "Master")))
)

(define-read-only (get-user-reputation (user principal))
  (match (map-get? user-profiles { user: user })
    profile (get reputation-score profile)
    u0
  )
)

(define-read-only (get-user-tier (user principal))
  (match (map-get? user-profiles { user: user })
    profile (get reputation-tier profile)
    TIER-NOVICE
  )
)

(define-read-only (get-trust-multiplier (user principal))
  (match (map-get? user-profiles { user: user })
    profile (get trust-multiplier profile)
    u100
  )
)

(define-read-only (get-contract-stats)
  {
    total-users: (var-get total-users),
    total-ratings: (var-get total-ratings),
    reputation-pool: (var-get reputation-pool)
  }
)

