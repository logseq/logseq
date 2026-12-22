;; Run from the repository root with bb .github/scripts/test_ci_approval.clj
(require '[clj-yaml.core :as yaml]
         '[clojure.test :refer [deftest is run-tests]])

(defn workflow [file]
  (yaml/parse-string (slurp (str ".github/workflows/" file ".yml"))))

(deftest lui-ci-approval
  (let [{:keys [jobs concurrency]} (workflow "refactor-lui")
        initial (remove :needs (vals jobs))
        approval (first initial)
        rtc-jobs (vals (:jobs (workflow "rtc-verification")))]
    (is (= 1 (count initial)) "Only the approval check should start before review")
    (is (re-find #"CI approval.*Review deployments" (:name approval))
        "The PR check should tell maintainers where to approve CI")
    (is (= (get-in (workflow "build") [:jobs :typos :environment])
           (:environment approval))
        "LUI should apply the same approval policy as the main CI workflow")
    (is (= 1 (count (filter :environment (concat (vals jobs) rtc-jobs))))
        "The build jobs should not ask for a second approval")
    (is (= "${{ github.workflow }}-${{ github.ref }}" (:group concurrency)))
    (is (true? (:cancel-in-progress concurrency))
        "A new commit should cancel any pending approval for this ref")))

(let [{:keys [fail error]} (run-tests)]
  (System/exit (if (zero? (+ fail error)) 0 1)))
