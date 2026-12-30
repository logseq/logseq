(ns logseq.common.config-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [logseq.common.config :as common-config]))

(deftest remove-hidden-files
  (let [files [(str "pages/" (sample "foo.md")) "pages/bar.md"
               "script/README.md" "script/config.edn"
               "dev/README.md" "dev/config.edn"]]
    (is (= [(str "pages/" (sample "foo.md")) "pages/bar.md"]
           (common-config/remove-hidden-files
            files
            {:hidden ["script" "/dev"]}
            identity))
        "Removes hidden relative files")

    (is (= [(str "/pages/" (sample "foo.md")) "/pages/bar.md"]
           (common-config/remove-hidden-files
            (map #(str "/" %) files)
            {:hidden ["script" "/dev"]}
            identity))
        "Removes hidden files if they start with '/'")))

(deftest local-relative-asset?
  (testing "local-relative-asset?"
    (is (common-config/local-relative-asset? (str "assets/" (sample "test.png"))))
    (is (common-config/local-relative-asset? (str "../assets/" (sample "test.png"))))
    (is (common-config/local-relative-asset? (str "./assets/" (sample "test.png"))))
    (is (not (common-config/local-relative-asset? "assets://")))
    (is (not (common-config/local-relative-asset? (str "assets://" (sample "test.png")))))
    (is (not (common-config/local-relative-asset? (str "http://assets/" (sample "test.png")))))
    (is (not (common-config/local-relative-asset? (str "file://assets/" (sample "test.png")))))
    (is (not (common-config/local-relative-asset? nil))))
  (testing "Windows backslash paths"
    (is (common-config/local-relative-asset? "assets\\test.png"))))

(deftest graph-repo-names-trim-surrounding-whitespace
  (doseq [repo [(str "  " (sample "demo  ")) (str "  logseq_db_" (sample "demo  ")) (str "logseq_db_ " (sample "demo "))]]
    (is (= (sample "demo") (common-config/strip-leading-db-version-prefix repo)))
    (is (= (str "logseq_db_" (sample "demo")) (common-config/canonicalize-db-version-repo repo))))
  (is (nil? (common-config/canonicalize-db-version-repo "   "))))
