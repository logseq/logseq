(ns logseq.e2e.self-test-log
  "For the self-tests of the e2e helpers' retries, which fail on purpose: runs
  such a failure, keeping the `E2E-RETRY` lines it printed as they are for
  the test's assertions, and replays its output with those lines relabeled
  `E2E-SELFTEST-RETRY`, which has no `E2E-RETRY` in it. The test log still
  shows them, while every line of a CI log with `E2E-RETRY` in it stays a
  real retry, which flake monitoring counts."
  (:require [clojure.string :as string]))

(def retry-prefix
  "Prefix of the line a helper prints for a failed attempt (`util/print-retry!`)."
  "E2E-RETRY:")

(def self-test-retry-prefix
  "Prefix of that line as a self-test replays it."
  "E2E-SELFTEST-RETRY:")

(defn relabel
  "`line`, with an `E2E-RETRY:` prefix relabeled `E2E-SELFTEST-RETRY:`."
  [line]
  (if (string/starts-with? line retry-prefix)
    (str self-test-retry-prefix (subs line (count retry-prefix)))
    line))

(defn run-logged
  "Runs `f`, returning [its value or the error it threw, the `E2E-RETRY`
  lines it printed, as printed]. Replays its output, relabeled, so the lines
  show in the test log."
  [f]
  (let [*result (atom nil)
        out (with-out-str
              (reset! *result (try (f) (catch Throwable e e))))
        lines (string/split-lines out)]
    (when-not (string/blank? out)
      (doseq [line lines]
        (println (relabel line)))
      (flush))
    [@*result (filterv #(string/starts-with? % retry-prefix) lines)]))
