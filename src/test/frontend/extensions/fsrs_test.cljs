(ns frontend.extensions.fsrs-test
  (:require [cljs.test :as test :refer [async deftest is testing]]
            [frontend.extensions.fsrs :as fsrs]
            [frontend.handler.property :as property-handler]
            [frontend.state :as state]
            [promesa.core :as p]))

(defn- extends-card-block
  []
  {:db/id 7
   :block/uuid (random-uuid)
   :block/tags [{:db/ident :user.class/Project
                 :logseq.property.class/extends [{:db/ident :logseq.class/Card}]}]
   :block/created-at (js/Date.now)})

(defn- deep-extends-card-block
  "A #Project card three extends edges below Card: Project -> Milestone -> Work -> Card.
  Mirrors the nested maps produced by the recursive pull in `repeat-card!`."
  []
  {:db/id 8
   :block/uuid (random-uuid)
   :block/tags [{:db/ident :user.class/Project
                 :logseq.property.class/extends
                 [{:db/ident :user.class/Milestone
                   :logseq.property.class/extends
                   [{:db/ident :user.class/Work
                     :logseq.property.class/extends
                     [{:db/ident :logseq.class/Card}]}]}]}]
   :block/created-at (js/Date.now)})

(deftest card-block?-matches-worker-structured-children
  (testing "direct Card tag"
    (is (true? (#'fsrs/card-block? {:block/tags [{:db/ident :logseq.class/Card}]}))))
  (testing "tag that extends Card"
    (is (true? (#'fsrs/card-block? (extends-card-block)))))
  (testing "nested tag that extends a Card child"
    (is (true? (#'fsrs/card-block?
                {:block/tags [{:db/ident :user.class/Project
                               :logseq.property.class/extends
                               [{:db/ident :user.class/Mid
                                 :logseq.property.class/extends [{:db/ident :logseq.class/Card}]}]}]}))))
  (testing "unrelated tag"
    (is (false? (#'fsrs/card-block? {:block/tags [{:db/ident :user.class/Project}]}))))
  (testing "no tags"
    (is (false? (#'fsrs/card-block? {:block/tags []})))))

(deftest get-card-map-returns-map-only-for-cards
  (is (some? (#'fsrs/get-card-map (extends-card-block)))
      "A #Project block whose tag extends Card must get a card-map, matching the worker.")
  (is (nil? (#'fsrs/get-card-map {:block/tags [{:db/ident :user.class/Project}]}))
      "rating-btns relies on nil to skip due-date computation for non-cards"))

(deftest rating-extends-card-persists-state
  (async done
    ;; Deepest case: the pulled entity's tags carry extends all the way to Card
    ;; (mirrors the recursive pull in `repeat-card!`), so rating must persist.
    (let [block (deep-extends-card-block)
          persisted (atom nil)
          appended (atom nil)]
      (-> (p/with-redefs [state/<invoke-db-worker
                          (fn [api & args]
                            (case api
                              :thread-api/pull
                              (p/resolved block)
                              :thread-api/fsrs-append-review
                              (do (reset! appended (second args)) (p/resolved nil))
                              :thread-api/get-fsrs-due-card-block-ids
                              (p/resolved [])))
                          property-handler/set-block-properties!
                          (fn [_block-id properties]
                            (reset! persisted properties)
                            (p/resolved nil))
                          state/get-current-repo (constantly "test-graph")]
            (#'fsrs/rate-card! "test-graph" (:db/id block) :good 1500))
          (p/then
           (fn [_]
             (is (some? (:logseq.property.fsrs/state @persisted))
                 "Rating a card three extends edges below Card must persist.")
             (is (some? (:logseq.property.fsrs/due @persisted)))
             (is (some? @appended) "The review is logged after the card state")
             (is (= 3 (:rating @appended)))
             (is (= (str (:block/uuid block)) (:card-uuid @appended)))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally done)))))

(deftest rating-last-due-card-updates-due-count
  (async done
    (let [original-count (state/get-state :srs/cards-due-count)
          block-uuid (random-uuid)
          block {:db/id 42
                 :block/uuid block-uuid
                 :block/tags [{:db/ident :logseq.class/Card}]
                 :block/created-at (js/Date.now)}
          due-ids (atom [42])
          events (atom [])]
      (state/set-state! :srs/cards-due-count 1)
      (-> (p/with-redefs [state/get-current-repo (constantly "test-graph")
                          state/<invoke-db-worker
                          (fn [api & _args]
                            (case api
                              :thread-api/pull
                              (p/resolved block)
                              :thread-api/fsrs-append-review
                              (p/resolved nil)
                              :thread-api/get-fsrs-due-card-block-ids
                              (do (swap! events conj :count-refresh)
                                  (p/resolved @due-ids))))
                          property-handler/set-block-properties!
                          (fn [_block-id _properties]
                            (swap! events conj :rated)
                            (reset! due-ids [])
                            (p/resolved nil))]
            (#'fsrs/rate-card! "test-graph" 42 :good 1500))
          (p/then
           (fn [_]
             (is (= [:rated :count-refresh] @events)
                 "Rating persists first, then refreshes the due-card query.")
             (is (zero? (state/get-state :srs/cards-due-count))
                 "Sidebar due count resets after the last due card is rated.")))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (state/set-state! :srs/cards-due-count original-count)
             (done)))))))

(deftest fsrs-card-map-round-trips-through-js
  (let [card {:stability 3.9
              :stability-fast 3.1
              :difficulty 5.2
              :state :review
              :schedule-status "review"
              :reps 3
              :lapses 1
              :scheduled-days 4.5
              :learning-step 0
              :last-review (js/Date. 1767225600000)
              :due (js/Date. 1768000000000)
              :card-id "block-uuid"}
        js-card (#'fsrs/card->js card)
        round-tripped (#'fsrs/js->card js-card)]
    (is (= 2 (.-state js-card))
        "Card state keywords become ts-fsrs State numbers")
    (is (= (dissoc card :last-review :due)
           (dissoc round-tripped :last-review :due)))
    (is (= 1767225600000 (:last-review round-tripped))
        "Dates are stored as epoch millis")
    (is (= 1768000000000 (:due round-tripped)))))

(deftest stored-cljc-fsrs-card-is-upgraded
  (let [block {:db/id 9
               :block/uuid (random-uuid)
               :block/tags [{:db/ident :logseq.class/Card}]
               :logseq.property.fsrs/due 1768000000000
               :logseq.property.fsrs/state {:stability 10.25
                                            :difficulty 4.5
                                            :elapsed-days 6
                                            :scheduled-days 10
                                            :reps 4
                                            :lapses 0
                                            :state :review
                                            :last-repeat 1767000000000}}
        card (#'fsrs/get-card-map block)]
    (is (= 10.25 (:stability-fast card))
        "FSRS-7 fast stability seeds from the stored stability")
    (is (= 1767000000000 (:last-review card))
        "The cljc-fsrs :last-repeat instant becomes :last-review")
    (is (= 1768000000000 (:due card)))
    (is (= "review" (:schedule-status card)))
    (is (= 0 (:learning-step card)))
    (is (= (str (:block/uuid block)) (:card-id card))
        "The card id defaults to the block uuid")))

(deftest fsrs-7-schedule-matches-upstream
  ;; Golden values captured from fsrs-rs (FSRS-7) for a brand new card rated Good
  ;; at its creation instant; ts-fsrs produces the same numbers.
  (async done
    (let [created-at (.getTime (js/Date. "2026-01-01T00:00:00.000Z"))
          block {:db/id 10
                 :block/uuid (random-uuid)
                 :block/tags [{:db/ident :logseq.class/Card}]
                 :block/created-at created-at}
          ;; Pin the card id so the golden numbers do not depend on the block uuid.
          card (assoc (#'fsrs/get-card-map block) :card-id "block-uuid")]
      (-> (#'fsrs/<review-card card :good (js/Date. created-at))
          (p/then
           (fn [next-card]
             (is (= :review (:state next-card)))
             (is (< (js/Math.abs (- 3.9221 (:stability next-card))) 1e-6))
             (is (< (js/Math.abs (- 3.13768 (:stability-fast next-card))) 1e-6))
             (is (< (js/Math.abs (- 3.53072398 (:difficulty next-card))) 1e-6))
             (is (= (.getTime (js/Date. "2026-01-05T18:39:55.164Z"))
                    (:due next-card)))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally done)))))

(deftest revlog-entry-records-both-sides
  (let [block {:db/id 7 :block/uuid (random-uuid)}
        before {:state :review :last-review 1767000000000}
        next-card {:state :learning
                   :scheduled-days 0.25
                   :stability 12.5
                   :stability-fast 9.5
                   :difficulty 4.25}
        reviewed-at (js/Date. 1768000000000)
        entry (#'fsrs/->revlog-entry block before next-card :again reviewed-at 1500)]
    (is (= (str (:block/uuid block)) (:card-uuid entry)))
    (is (= 1768000000000 (:review-time entry)))
    (is (= 1 (:rating entry)) "Ratings are stored as ts-fsrs numbers")
    (is (= 2 (:state-before entry)))
    (is (= 1 (:state-after entry)))
    (is (= (/ (- 1768000000000 1767000000000) 86400000)
           (:elapsed-days entry)))
    (is (= 0.25 (:scheduled-days entry)))
    (is (= {:stability 12.5 :stabilityFast 9.5 :difficulty 4.25}
           (:memory entry)))
    (is (= 1500 (:duration-ms entry)))
    (is (some? (:tz-offset-min entry)))
    (is (= (- (.getTimezoneOffset reviewed-at)) (:tz-offset-min entry))
        "JS reports -480 for UTC+8; the log stores +480")))

(deftest review-duration-is-clamped
  (is (= 1500 (#'fsrs/review-duration-ms 1000 2500)))
  (is (= 0 (#'fsrs/review-duration-ms 5000 4000)) "clock skew clamps to 0")
  (is (= 300000 (#'fsrs/review-duration-ms 0 10000000))
      "an idle tab cannot log more than five minutes")
  (is (= 0 (#'fsrs/review-duration-ms nil 1000))))

(deftest revlog-entry-elapsed-days-is-zero-before-first-review
  (is (= 0 (#'fsrs/elapsed-days {} (js/Date. 1768000000000)))))

(deftest undo-requeues-the-undone-card-at-the-current-position
  (testing "a card rated at the end of the queue comes back last-but-current"
    (is (= [[:a :b :c] 2] (#'fsrs/requeue-undone-card [:a :b :c] 3 :c))))
  (testing "a card rated mid-queue is shown next and not duplicated"
    (is (= [[:b :a :c] 1] (#'fsrs/requeue-undone-card [:a :b :c] 1 :a))))
  (testing "re-inserting a card that is still queued keeps one copy"
    (is (= [[:a :b] 1] (#'fsrs/requeue-undone-card [:a :b] 1 :b))))
  (testing "an empty queue still accepts the card"
    (is (= [[:only] 0] (#'fsrs/requeue-undone-card nil 0 :only)))))


