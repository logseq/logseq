(ns frontend.util.url-test
  (:require [cljs.test :refer [deftest is testing]]
            [clojure.string :as string]
            [frontend.config :as config]
            [frontend.util.url :as url-util]))

(def ^:private app-origin config/production-web-app-url)

(deftest local-graph-id?-test
  (is (true? (url-util/local-graph-id? "00000000-b7a0-4824-9d31-60fdbf37d922")))
  (is (false? (url-util/local-graph-id? "remote-graph-uuid")))
  (is (false? (url-util/local-graph-id? "dc4b7cbd-65f7-4e76-9591-dcb3d14f11cf")))
  (is (false? (url-util/local-graph-id? nil)))
  (is (false? (url-util/local-graph-id? ""))))

(deftest web-page-url-requires-graph-id-test
  (let [page-url-f (some-> (resolve 'frontend.util.url/get-logseq-web-page-url) deref)]
    (is (fn? page-url-f) "Canonical page URL helper should exist")
    (when page-url-f
      (testing "page routes always include graph-id on a hash route"
        (is (= (str app-origin "/#/page/page-uuid?graph-id=remote-graph-uuid")
               (page-url-f app-origin "remote-graph-uuid" "page-uuid"))))
      (testing "missing graph-id fails instead of generating ambiguous page URL"
        (is (thrown? js/Error
                     (page-url-f app-origin nil "page-uuid")))))))

(deftest web-block-url-requires-graph-id-test
  (let [block-url-f (some-> (resolve 'frontend.util.url/get-logseq-web-block-url) deref)]
    (is (fn? block-url-f) "Canonical block URL helper should exist")
    (when block-url-f
      (testing "block copy URLs use the page hash route so same-tab navigation matches the router"
        (is (= (str app-origin "/#/page/block-uuid?graph-id=remote-graph-uuid")
               (block-url-f app-origin "remote-graph-uuid" "block-uuid")))
        (is (not (string/includes? (block-url-f app-origin "remote-graph-uuid" "block-uuid")
                                   "/#/block/"))))
      (testing "missing graph-id fails instead of generating ambiguous block URL"
        (is (thrown? js/Error
                     (block-url-f app-origin nil "block-uuid")))))))

(deftest entity-url-for-copy-prefers-web-url-then-desktop-url-test
  (testing "synced graphs copy the canonical web app hash URL"
    (is (= (str app-origin "/#/page/page-uuid?graph-id=remote-graph-uuid")
           (url-util/entity-url-for-copy app-origin
                                         "remote-graph-uuid"
                                         "logseq_db_work"
                                         "page-uuid"
                                         :page)))
    (is (= (str app-origin "/#/page/block-uuid?graph-id=remote-graph-uuid")
           (url-util/entity-url-for-copy app-origin
                                         "remote-graph-uuid"
                                         "logseq_db_work"
                                         "block-uuid"
                                         :block))))
  (testing "copied https URLs use the web app origin, not the marketing site"
    (let [page-url (url-util/entity-url-for-copy app-origin
                                                 "remote-graph-uuid"
                                                 "logseq_db_work"
                                                 "page-uuid"
                                                 :page)
          block-url (url-util/entity-url-for-copy app-origin
                                                  "remote-graph-uuid"
                                                  "logseq_db_work"
                                                  "block-uuid"
                                                  :block)]
      (is (string/starts-with? page-url (str app-origin "/#/page/")))
      (is (string/starts-with? block-url (str app-origin "/#/page/")))
      (is (not (string/includes? block-url "/#/block/")))
      (is (not (string/starts-with? page-url "https://logseq.com/")))
      (is (not (string/starts-with? block-url "https://logseq.com/")))))
  (testing "local-only graphs copy a desktop protocol URL instead of throwing"
    (is (= "logseq://graph/work?block-id=page-uuid"
           (url-util/entity-url-for-copy app-origin
                                         nil
                                         "logseq_db_work"
                                         "page-uuid"
                                         :page)))
    (is (= "logseq://graph/work?block-id=block-uuid"
           (url-util/entity-url-for-copy app-origin
                                         nil
                                         "logseq_db_work"
                                         "block-uuid"
                                         :block))))
  (testing "local graphs with a 00000000-prefixed graph-id still copy logseq://"
    (let [local-graph-id "00000000-b7a0-4824-9d31-60fdbf37d922"]
      (is (= "logseq://graph/work?block-id=page-uuid"
             (url-util/entity-url-for-copy app-origin
                                           local-graph-id
                                           "logseq_db_work"
                                           "page-uuid"
                                           :page)))
      (is (= "logseq://graph/work?block-id=block-uuid"
             (url-util/entity-url-for-copy app-origin
                                           local-graph-id
                                           "logseq_db_work"
                                           "block-uuid"
                                           :block)))
      (is (not (string/includes?
                (url-util/entity-url-for-copy app-origin
                                              local-graph-id
                                              "logseq_db_work"
                                              "page-uuid"
                                              :page)
                "app.logseq.com")))))
  (testing "self-hosted sync graphs copy logseq:// instead of app.logseq.com"
    (with-redefs [config/get-custom-sync-server-url (constantly "https://sync.example.com")]
      (is (= "logseq://graph/work?block-id=page-uuid"
             (url-util/entity-url-for-copy app-origin
                                           "remote-graph-uuid"
                                           "logseq_db_work"
                                           "page-uuid"
                                           :page)))
      (is (= "logseq://graph/work?block-id=block-uuid"
             (url-util/entity-url-for-copy app-origin
                                           "remote-graph-uuid"
                                           "logseq_db_work"
                                           "block-uuid"
                                           :block)))))
  (testing "missing graph identity and repo yields no URL"
    (is (nil? (url-util/entity-url-for-copy app-origin nil nil "page-uuid" :page)))
    (is (nil? (url-util/entity-url-for-copy app-origin "" "" "page-uuid" :page)))))

(deftest entity-url-for-copy-round-trips-through-web-url-parser-test
  (testing "copied page URLs parse back to the same page and graph"
    (is (= {:graph-id "remote-graph-uuid"
            :route {:to :page
                    :page-id "page-uuid"}}
           (url-util/parse-web-url-target
            (url-util/entity-url-for-copy app-origin
                                          "remote-graph-uuid"
                                          "logseq_db_work"
                                          "page-uuid"
                                          :page)))))
  (testing "copied block URLs use the page route with the block UUID"
    (is (= {:graph-id "remote-graph-uuid"
            :route {:to :page
                    :page-id "block-uuid"}}
           (url-util/parse-web-url-target
            (url-util/entity-url-for-copy app-origin
                                          "remote-graph-uuid"
                                          "logseq_db_work"
                                          "block-uuid"
                                          :block))))))

(deftest parse-web-url-target-reads-path-route-and-graph-id-test
  (let [parse-f (some-> (resolve 'frontend.util.url/parse-web-url-target) deref)]
    (is (fn? parse-f) "Web URL target parser should exist")
    (when parse-f
      (is (= {:graph-id "remote-graph-uuid"
              :route {:to :page
                      :page-id "page-uuid"}}
             (parse-f (str app-origin "/#/page/page-uuid?graph-id=remote-graph-uuid"))))
      (is (= {:graph-id "remote-graph-uuid"
              :route {:to :block
                      :block-id "block-uuid"}}
             (parse-f (str app-origin "/#/block/block-uuid?graph-id=remote-graph-uuid"))))
      (is (= {:graph-id "remote-graph-uuid"
              :route {:to :page
                      :page-id "page-uuid"}}
             (parse-f "https://logseq.com/page/page-uuid?graph-id=remote-graph-uuid")))
      (is (= {:graph-id "remote-graph-uuid"
              :route {:to :block
                      :block-id "block-uuid"}}
             (parse-f "https://logseq.com/block/block-uuid?graph-id=remote-graph-uuid")))
      (is (= {:graph-id "dc4b7cbd-65f7-4e76-9591-dcb3d14f11cf"
              :route {:to :page
                      :page-id "00000001-2026-0520-0000-000000000000"}}
             (parse-f "http://localhost:3001/#/page/00000001-2026-0520-0000-000000000000?graph-id=dc4b7cbd-65f7-4e76-9591-dcb3d14f11cf"))))))

(deftest parse-web-url-target-reads-compatibility-graph-identifier-test
  (let [parse-f (some-> (resolve 'frontend.util.url/parse-web-url-target) deref)]
    (is (fn? parse-f) "Web URL target parser should exist")
    (when parse-f
      (is (= {:graph-identifier "work"}
             (parse-f "https://logseq.com/#/?graph=work")))
      (is (= {:graph-identifier "work"
              :route {:to :page
                      :page-id "Home"}}
             (parse-f "https://logseq.com/#/page/Home?graph=work")))
      (is (= {:graph-identifier "work"
              :route {:to :page
                      :page-id "Home"}}
             (parse-f "https://logseq.com/?graph=work#/page/Home")))
      (is (= {:graph-id "remote-graph-uuid"
              :route {:to :page
                      :page-id "Home"}}
             (parse-f "https://logseq.com/#/page/Home?graph=work&graph-id=remote-graph-uuid"))))))
