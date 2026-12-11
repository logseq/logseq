(ns frontend.config-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.config :as config]
            [frontend.state :as state]
            [logseq.common.config :as common-config]))

(deftest get-local-dir-uses-encoded-directory-name
  (with-redefs [state/get-state (fn [] {:system/info {:home-dir "/tmp/home"}})]
    (is (= "/tmp/home/logseq/graphs/foo~2Fbar"
           (config/get-local-dir (str common-config/db-version-prefix "foo/bar"))))))

(deftest get-local-dir-uses-system-info-graphs-dir
  (with-redefs [state/get-state (fn [] {:system/info {:home-dir "/tmp/home"
                                                     :graphs-dir "/custom/graphs"}})]
    (is (= "/custom/graphs/foo~2Fbar"
           (config/get-local-dir (str common-config/db-version-prefix "foo/bar"))))))

(deftest get-electron-backup-dir-uses-unified-backup-directory
  (with-redefs [state/get-state (fn [] {:system/info {:home-dir "/tmp/home"}})]
    (is (= "/tmp/home/logseq/graphs/foo~2Fbar/backup"
           (config/get-electron-backup-dir (str common-config/db-version-prefix "foo/bar"))))))

(deftest custom-url->ws-url-test
  (testing "https URL becomes wss"
    (is (= "wss://my-server.example.com/sync/%s"
           (config/custom-url->ws-url "https://my-server.example.com"))))

  (testing "http URL becomes ws"
    (is (= "ws://localhost:8787/sync/%s"
           (config/custom-url->ws-url "http://localhost:8787"))))

  (testing "trailing slashes are stripped"
    (is (= "wss://my-server.example.com/sync/%s"
           (config/custom-url->ws-url "https://my-server.example.com/")))
    (is (= "wss://my-server.example.com/sync/%s"
           (config/custom-url->ws-url "https://my-server.example.com///"))))

  (testing "preserves port in URL"
    (is (= "wss://example.com:3000/sync/%s"
           (config/custom-url->ws-url "https://example.com:3000"))))

  (testing "preserves subpath in host"
    ;; Users should only provide a base URL, but verify trailing path doesn't break things
    (is (= "wss://example.com/api/sync/%s"
           (config/custom-url->ws-url "https://example.com/api")))))

(deftest custom-url->http-base-test
  (testing "returns URL as-is when no trailing slash"
    (is (= "https://my-server.example.com"
           (config/custom-url->http-base "https://my-server.example.com"))))

  (testing "strips trailing slashes"
    (is (= "https://my-server.example.com"
           (config/custom-url->http-base "https://my-server.example.com/")))
    (is (= "https://my-server.example.com"
           (config/custom-url->http-base "https://my-server.example.com///"))))

  (testing "preserves http scheme"
    (is (= "http://localhost:8787"
           (config/custom-url->http-base "http://localhost:8787"))))

  (testing "preserves port"
    (is (= "https://example.com:3000"
           (config/custom-url->http-base "https://example.com:3000/")))))

(deftest default-urls-are-returned-when-no-custom-url
  (testing "db-sync-ws-url returns default when no custom URL is set"
    ;; In test environment, node-test? is true so get-custom-sync-server-url
    ;; always returns nil, meaning we always get the default
    (is (string? (config/db-sync-ws-url)))
    (is (= config/default-db-sync-ws-url (config/db-sync-ws-url))))

  (testing "db-sync-http-base returns default when no custom URL is set"
    (is (string? (config/db-sync-http-base)))
    (is (= config/default-db-sync-http-base (config/db-sync-http-base)))))

(deftest valid-sync-server-url?-test
  (testing "accepts http and https URLs"
    (is (config/valid-sync-server-url? "https://my-server.example.com"))
    (is (config/valid-sync-server-url? "http://localhost:8787")))

  (testing "rejects non-URL strings"
    (is (not (config/valid-sync-server-url? "not a url")))
    (is (not (config/valid-sync-server-url? "")))
    (is (not (config/valid-sync-server-url? nil)))))

(deftest jpeg-xl-is-an-image-format
  (is (contains? (common-config/img-formats) :jxl))
  (is (contains? config/image-formats :jxl)))

(deftest production-web-app-url-is-the-stable-app-origin
  (is (= "https://app.logseq.com" config/production-web-app-url))
  (is (not= "https://logseq.com" config/production-web-app-url)))

(deftest get-export-css-path-is-absolute-disk-path
  (with-redefs [config/get-repo-dir (constantly "/graphs/demo")]
    (is (= "/graphs/demo/logseq/export.css"
           (config/get-export-css-path "logseq_db_demo")))))

(deftest get-custom-css-path-is-relative-for-db-graphs
  (is (= "logseq/custom.css"
         (config/get-custom-css-path "logseq_db_demo"))))
