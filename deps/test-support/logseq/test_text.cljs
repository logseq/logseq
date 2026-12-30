(ns logseq.test-text)

;; Run the same fixtures in a separate process so async tests, databases and
;; namespace-level data all use the same variant without sharing mutable state.
(def prefix
  (if (= "1" (.-LOGSEQ_TEST_UNICODE js/process.env))
    "é探𠮷한글かなالعربيةעבריתनमस्तेก้q\u0301👩🏽‍💻🏳️‍🌈🇺🇳"
    ""))

(defn sample [s]
  (str prefix s))
