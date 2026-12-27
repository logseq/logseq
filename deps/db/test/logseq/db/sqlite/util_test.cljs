(ns logseq.db.sqlite.util-test
  "Tests for logseq.db.sqlite.util's transit"
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.db.sqlite.util :as sqlite-util]))

(deftest write-transit-str-after-a-failed-write
  (testing "A write after one that fails reads back as written. The writer
  caches what it writes, writing it again as a code its reader decodes from
  what it read: a key new to the reader, as a code, isn't it."
    (let [k (keyword "test" (str "key-" (random-uuid)))]
      (is (thrown? js/Error (sqlite-util/write-transit-str {k :test/value :test/fn (fn [])}))
          "a fn doesn't write")
      (is (= {k :test/value}
             (sqlite-util/read-transit-str (sqlite-util/write-transit-str {k :test/value}))))
      (is (thrown? js/Error (sqlite-util/write-transit-str (ex-info "failed" {:f (fn [])})))
          "nor does an ex-info with a fn in its data")
      (is (= "Cannot write"
             (ex-message (sqlite-util/read-transit-str
                          (sqlite-util/write-transit-str (js/Error. "Cannot write")))))
          "an error written next, its :message too, reads back with its message"))))

(deftest write-transit-str-after-a-failed-write-whose-print-fails
  (testing "Even when printing the value whose write failed fails too, a JS
  object that holds itself, a write after it reads back as written"
    (let [o #js {}]
      (aset o "selfref" o)
      (is (thrown? js/Error (sqlite-util/write-transit-str o)))
      (is (= {"selfref" :test/value}
             (sqlite-util/read-transit-str (sqlite-util/write-transit-str {"selfref" :test/value})))))))
