(ns logseq.test-text
  (:require ["fs" :as fs]))

;; Dependency test runners start in the package directory.
(def ^:private fixtures
  (js/JSON.parse (fs/readFileSync "../../test/fixtures/unicode.json" "utf8")))

(defn- fixture [fixture-key]
  (or (aget fixtures fixture-key)
      (throw (js/Error. (str "Missing Unicode fixture: " fixture-key)))))

;; Run the same fixtures in a separate process so async tests, databases and
;; namespace-level data all use the same variant without sharing mutable state.
(def prefix
  (if (= "1" (.-LOGSEQ_TEST_UNICODE js/process.env))
    (fixture "deps_rich")
    ""))

(defn sample [s]
  (str prefix s))

(def rare-han (fixture "rare_han"))
(def hebrew (fixture "hebrew"))
(def hangul (fixture "hangul"))
(def un-flag (fixture "un_flag"))
(def arabic (fixture "arabic"))
(def hindi (fixture "hindi"))
(def family (fixture "family"))
(def q-acute (fixture "q_acute"))
(def e-nfd (fixture "e_nfd"))
(def han-grin (fixture "han_grin"))
(def aleph (fixture "aleph"))
(def han (fixture "han"))
(def grin-nfd (fixture "grin_nfd"))
(def han-grin-nfd (fixture "han_grin_nfd"))
(def technologist (fixture "woman_technologist_medium"))
(def page-label (str rare-han technologist))
(def sync-page (fixture "sync_page"))
(def sync-title (fixture "sync_title"))
(def heart (fixture "heart"))
(def thumb-medium (fixture "thumb_medium"))
(def han-rocket (fixture "han_rocket"))
