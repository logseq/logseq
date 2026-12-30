(ns logseq.graph-parser.property-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [are deftest is testing]]
            [logseq.graph-parser.property :as gp-property]))

(def test-db "test-db")

(deftest test-remove-properties-with-unmatched-fences
  (doseq [content [(str "```text\n```python\ncaption:: " (sample "sample\n```"))
                   (str "```text\nline\n```extra\ncaption:: " (sample "sample"))]]
    (is (= content (gp-property/remove-properties :markdown content)))))

(deftest test->new-properties
  (are [x y] (= (gp-property/->new-properties x) y)
    ":PROPERTIES:\n:foo: bar\n:END:"
    "foo:: bar"

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:END:")
    (sample "hello\nfoo:: bar")

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:nice: bingo\n:END:")
    (sample "hello\nfoo:: bar\nnice:: bingo")

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:nice: bingo\n:END:")
    (sample "hello\nfoo:: bar\nnice:: bingo")

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:nice: bingo\n:END:\nnice")
    (sample "hello\nfoo:: bar\nnice:: bingo\nnice")

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:nice:\n:END:\nnice")
    (sample "hello\nfoo:: bar\nnice:: \nnice")

    (sample "hello\n:PROPERTIES:\n:foo: bar\n:nice\n:END:\nnice")
    (sample "hello\nfoo:: bar\n:nice\nnice")))

(deftest test-remove-properties
  (testing "properties with non-blank lines"
    (are [x y] (= x y)
      (gp-property/remove-properties :org (str "** " (sample "hello\n:PROPERTIES:\n:x: y\n:END:\n")))
      (str "** " (sample "hello"))

      (gp-property/remove-properties :org (str "** " (sample "hello\n:PROPERTIES:\n:x: y\na:b\n:END:\n")))
      (str "** " (sample "hello"))

      (gp-property/remove-properties :markdown (str "** " (sample "hello\nx:: y\na:: b\n")))
      (str "** " (sample "hello"))

      (gp-property/remove-properties :markdown (str "** " (sample "hello\nx:: y\na::b\n")))
      (str "** " (sample "hello"))))

  (testing "properties with blank lines"
    (are [x y] (= x y)
      (gp-property/remove-properties :org (str "** " (sample "hello\n:PROPERTIES:\n\n:x: y\n:END:\n")))
      (str "** " (sample "hello"))

      (gp-property/remove-properties :org (str "** " (sample "hello\n:PROPERTIES:\n:x: y\n\na:b\n:END:\n")))
      (str "** " (sample "hello"))))

  (testing "invalid-properties"
    (are [x y] (= x y)
      (gp-property/remove-properties :markdown (sample "hello\nnice\nfoo:: bar"))
      (sample "hello\nnice\nfoo:: bar")

      (gp-property/remove-properties :markdown (sample "hello\nnice\nfoo:: bar\ntest"))
      (sample "hello\nnice\nfoo:: bar\ntest")

      (gp-property/remove-properties :markdown (str "** " (sample "hello\nx:: y\n\na:: b\n")))
      (str "** " (sample "hello\n\na:: b")))))
