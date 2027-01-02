(ns frontend.handler.assets-test
  (:require [cljs.test :refer [async deftest is testing]]
            [frontend.config :as config]
            [frontend.fs :as fs]
            [frontend.handler.assets :as assets]
            [frontend.state :as state]
            [frontend.util :as util]
            [logseq.common.path :as path]
            [promesa.core :as p]))

(defn- uint8->vec
  [^js payload]
  (js->clj (js/Array.from payload)))

(deftest coerce-array-buffer-to-uint8-test
  (let [source (js/Uint8Array. #js [1 2 3])
        output (#'assets/->uint8 (.-buffer source))]
    (is (instance? js/Uint8Array output))
    (is (= [1 2 3] (uint8->vec output)))))

(deftest coerce-array-buffer-view-to-uint8-test
  (let [source (js/Uint8Array. #js [9 8 7 6])
        view (js/DataView. (.-buffer source) 1 2)
        output (#'assets/->uint8 view)]
    (is (instance? js/Uint8Array output))
    (is (= [8 7] (uint8->vec output)))))

(deftest coerce-buffer-like-object-to-uint8-test
  (let [buffer-like #js {:type "Buffer"
                         :data #js [10 11 12]}
        output (#'assets/->uint8 buffer-like)]
    (is (instance? js/Uint8Array output))
    (is (= [10 11 12] (uint8->vec output)))))

(deftest coerce-buffer-like-map-to-uint8-test
  (let [buffer-like {"type" "Buffer"
                     "data" [13 14 15]}
        output (#'assets/->uint8 buffer-like)]
    (is (instance? js/Uint8Array output))
    (is (= [13 14 15] (uint8->vec output)))))

(deftest coerce-buffer-like-object-with-seq-data-to-uint8-test
  (let [buffer-like #js {:type "Buffer"
                         :data [16 17 18]}
        output (#'assets/->uint8 buffer-like)]
    (is (instance? js/Uint8Array output))
    (is (= [16 17 18] (uint8->vec output)))))

(deftest coerce-indexed-byte-object-to-uint8-test
  (let [buffer-like #js {"0" 19
                         "1" 20
                         "2" 21}
        output (#'assets/->uint8 buffer-like)]
    (is (instance? js/Uint8Array output))
    (is (= [19 20 21] (uint8->vec output)))))

(deftest coerce-indexed-byte-map-to-uint8-test
  (let [buffer-like {"0" 22
                     "1" 23
                     "2" 24}
        output (#'assets/->uint8 buffer-like)]
    (is (instance? js/Uint8Array output))
    (is (= [22 23 24] (uint8->vec output)))))

(deftest get-all-assets-does-not-readdir-missing-assets-dir
  (async done
    (let [readdir-calls (atom 0)
          original-assets-root config/get-current-repo-assets-root
          original-stat fs/stat
          original-readdir fs/readdir]
      (set! config/get-current-repo-assets-root (constantly "/tmp/graph/assets"))
      (set! fs/stat (fn [path]
                      (is (= "/tmp/graph/assets" path))
                      (p/rejected (js/Error. "ENOENT"))))
      (set! fs/readdir (fn [& _args]
                         (swap! readdir-calls inc)
                         (p/rejected (js/Error. "readdir should not be called"))))
      (-> (p/let [result (assets/<get-all-assets)]
            (is (= [] result))
            (is (zero? @readdir-calls)))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))))
          (p/finally (fn []
                       (set! config/get-current-repo-assets-root original-assets-root)
                       (set! fs/stat original-stat)
                       (set! fs/readdir original-readdir)
                       (done)))))))

(deftest get-all-assets-keeps-sandbox-directories
  (async done
    (-> (p/loop [cases [["/tmp/graph/assets" "b c.png"]
                         ;; stored encoded in the browser fs
                         ["memory:///graph/assets" "b%20c.png"]]]
          (when-let [[root file-name] (first cases)]
            (p/let [result (p/with-redefs [config/get-current-repo-assets-root (constantly root)
                                           fs/stat (fn [_path] (p/resolved {}))
                                           fs/readdir (fn [& _args]
                                                        (p/resolved [(path/path-join root "a.png")
                                                                     (path/path-join root "storages/my-plugin/b c.png")]))
                                           fs/read-file-raw (fn [_path & _args] (p/resolved "data"))]
                             (assets/<get-all-assets))]
              (is (= [["assets/a.png" "data"]
                      [(str "assets/storages/my-plugin/" file-name) "data"]]
                     (js->clj result))
                  root)
              (p/recur (rest cases)))))
        (p/catch (fn [e] (is false (str "unexpected error: " e))))
        (p/finally done))))

(deftest resolve-asset-real-path-url-electron-test
  (with-redefs [util/electron? (constantly true)
                config/get-repo-dir (constantly "/Users/charlie/graph")]
    (is (= "assets:///Users/charlie/graph/assets/test.png"
           (#'assets/resolve-asset-real-path-url "some-repo" "assets/test.png")))))

(deftest normalize-asset-resource-url-electron-test
  (with-redefs [util/electron? (constantly true)]
    (is (= "assets:///Users/charlie/graph/assets/test.png"
           (assets/normalize-asset-resource-url "/Users/charlie/graph/assets/test.png")))))

(deftest normalize-asset-resource-url-electron-windows-test
  (with-redefs [util/electron? (constantly true)
                util/win32? true]
    (is (= "assets:///C/logseq__colon/Users/charlie/graph/assets/test.png"
           (assets/normalize-asset-resource-url "C:/Users/charlie/graph/assets/test.png")))))

(deftest file-path->assets-url-does-not-double-encode-percent-spaces-test
  (with-redefs [util/electron? (constantly true)
                config/get-repo-dir (constantly "/workspace/graph")]
    (let [expected "assets:///workspace/shared/logseq-qa/fixtures/path%20spaces/qa%20image.png"]
      (testing "percent-encoded absolute path encodes %20 once"
        (is (= expected
               (assets/file-path->assets-url
                "/workspace/shared/logseq-qa/fixtures/path%20spaces/qa%20image.png"))))
      (testing "literal-space absolute path encodes %20 once"
        (is (= expected
               (assets/file-path->assets-url
                "/workspace/shared/logseq-qa/fixtures/path spaces/qa image.png"))))
      (testing "percent-encoded file URL encodes %20 once"
        (is (= expected
               (assets/file-path->assets-url
                "file:///workspace/shared/logseq-qa/fixtures/path%20spaces/qa%20image.png"))))
      (testing "literal-space file URL encodes %20 once"
        (is (= expected
               (assets/file-path->assets-url
                "file:///workspace/shared/logseq-qa/fixtures/path spaces/qa image.png"))))
      (testing "already-encoded assets URL is not encoded again"
        (is (= expected
               (assets/file-path->assets-url expected))))
      (testing "literal % that is not a valid escape stays literal"
        (is (= "assets:///workspace/shared/logseq-qa/fixtures/50%25ba%25zz.png"
               (assets/file-path->assets-url
                "/workspace/shared/logseq-qa/fixtures/50%ba%zz.png"))))
      (testing "file URL keeps a literal %20 filename"
        (is (= "assets:///tmp/a%2520b.png"
               (assets/file-path->assets-url "file:///tmp/a%2520b.png"))))
      (testing "an undecodable filename does not block escapes in other segments"
        (is (= "assets:///tmp/my%20photos/50%25ba.png"
               (assets/file-path->assets-url "/tmp/my%20photos/50%ba.png"))))
      (testing "file URL with an encoded Windows drive colon resolves to a drive path"
        (is (= "assets:///C/logseq__colon/Users/a%20b.png"
               (assets/file-path->assets-url "file:///C%3A/Users/a%20b.png"))))
      (testing "literal % in the repo dir is not decoded"
        (with-redefs [config/get-repo-dir (constantly "/workspace/graph%20dir")]
          (is (= "assets:///workspace/graph%2520dir/a.png"
                 (assets/file-path->assets-url "a.png"))))))))

(deftest make-asset-url-electron-test
  (async done
    (with-redefs [util/electron? (constantly true)
                  config/get-repo-dir (constantly "/Users/charlie/graph")]
      (-> (assets/<make-asset-url "assets/test.png")
          (p/then (fn [url]
                    (is (= "assets:///Users/charlie/graph/assets/test.png" url))
                    (done)))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))
                     (done)))))))

(deftest make-asset-url-electron-windows-test
  (async done
    (with-redefs [util/electron? (constantly true)
                  util/win32? true
                  config/get-repo-dir (constantly "C:/Users/charlie/graph")]
      (-> (assets/<make-asset-url "assets/test.png")
          (p/then (fn [url]
                    (is (= "assets:///C/logseq__colon/Users/charlie/graph/assets/test.png" url))
                    (done)))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))
                     (done)))))))

(deftest asset-protocol-url->media-url-keeps-electron-assets-protocol-test
  (with-redefs [util/electron? (constantly true)]
    (let [url "assets:///C/logseq__colon/Users/charlie/graph/assets/test.mp3"]
      (is (= url
             (assets/asset-protocol-url->media-url url))))))

(deftest local-file-iframe-src->assets-url-test
  (with-redefs [state/get-current-repo (constantly "example")
                config/get-repo-dir (constantly "C:/graph")]
    (doseq [[src expected]
            [["file:///C:/docs/example.html?mode=dark#section"
              "assets:///C/logseq__colon/docs/example.html?mode=dark#section"]
             ["FILE:///tmp/a%23b%3Fc.html" "assets:///tmp/a%23b%3Fc.html"]
             ["file:///tmp/a&b.html" "assets:///tmp/a%26b.html"]
             ["file:///tmp/a%2523b.html" "assets:///tmp/a%2523b.html"]
             ["file://server/share/example.html" "assets://server/share/example.html"]
             ["../assets/100%20done%.html?mode=dark#section"
              "assets:///C/logseq__colon/graph/assets/100%20done%25.html?mode=dark#section"]
             ["assets/%FF.html" "assets:///C/logseq__colon/graph/assets/%25FF.html"]
             ["./assets/example.html" "assets:///C/logseq__colon/graph/assets/example.html"]
             ["https://example.com/example.html" nil]
             ["//example.com/example.html" nil]
             ["javascript:alert(1)" nil]
             ["assets:///tmp/example.html" nil]
             ["assets-other/example.html" nil]
             ["file://[invalid" nil]]]
      (testing src
        (is (= expected (assets/local-file-iframe-src->assets-url src)))))))
