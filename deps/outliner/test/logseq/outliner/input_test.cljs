(ns logseq.outliner.input-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.db.test.helper :as db-test]
            [logseq.graph-parser.db-input :as db-input]
            [logseq.outliner.page :as outliner-page]))

(defn- parse-title
  [title]
  (db-input/parse-block-input
   {:block/title title}
   {:repo "logseq_db_editor"
    :user-config {}
    :date-formatter "MMM do, yyyy"
    :cached-refs []
    :resolve-refs (fn [refs _ _] refs)}))

(deftest parse-colored-highlight-is-not-a-page-ref
  (testing "[[#blue]]==text== is not extracted as a hashed page name"
    (let [parsed (parse-title "[[#blue]]==highlighted text==")]
      (is (= "[[#blue]]==highlighted text==" (:block/title parsed)))
      (is (empty? (:block/refs parsed)))))

  (testing "other built-in highlight colors parse the same way"
    (doseq [color ["yellow" "red" "pink" "green" "purple" "gray"]]
      (let [title (str "[[#" color "]]==text==")
            parsed (parse-title title)]
        (is (= title (:block/title parsed)))
        (is (empty? (:block/refs parsed))))))

  (testing "user page names that include # are still extracted so save can reject them"
    (let [parsed (parse-title "[[foo#bar]]")]
      (is (some (fn [ref]
                  (and (map? ref)
                       (or (= "foo#bar" (:block/title ref))
                           (= "fooHashTag-bar" (:block/title ref)))))
                (:block/refs parsed)))))

  (testing "HashTag-blue remains a page ref"
    (let [parsed (parse-title "[[HashTag-blue]]")]
      (is (some (fn [ref]
                  (and (map? ref)
                       (= "HashTag-blue" (:block/title ref))))
                (:block/refs parsed)))))

  (testing "explicit page create still rejects #"
    (let [conn (db-test/create-conn)]
      (is (thrown-with-msg?
           js/Error
           #"Page name can't include \"#\"."
           (outliner-page/create! conn "#blue" {})))
      (is (thrown-with-msg?
           js/Error
           #"Page name can't include \"#\"."
           (outliner-page/create! conn "foo#bar" {}))))))
