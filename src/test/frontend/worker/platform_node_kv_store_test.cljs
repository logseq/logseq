(ns frontend.worker.platform-node-kv-store-test
  "kv-store.json is shared by the workers of every open graph"
  (:require ["fs" :as fs]
            ["fs/promises" :as fs-promises]
            ["path" :as node-path]
            [cljs.test :refer [async deftest is]]
            [frontend.test.node-helper :as node-helper]
            [frontend.worker.platform.node :as platform-node]
            [promesa.core :as p]))

(defn- <kv
  "The kv-store of a new graph worker platform on root-dir"
  [root-dir]
  (p/let [platform (platform-node/node-platform {:root-dir root-dir})]
    (:kv platform)))

(deftest kv-store-keeps-keys-set-by-two-graph-workers-test
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-workers")]
      (-> (p/let [kv-x (<kv root-dir)
                  kv-y (<kv root-dir)
                  ;; Both workers have read the file before either writes
                  _ ((:get kv-x) "any")
                  _ ((:get kv-y) "any")
                  _ ((:set! kv-x) "e2ee-password" "pw")
                  _ ((:set! kv-y) "aes-key###graph-y" "aes-y")
                  kv-reopened (<kv root-dir)
                  password ((:get kv-reopened) "e2ee-password")
                  aes-key ((:get kv-reopened) "aes-key###graph-y")
                  password-in-y ((:get kv-y) "e2ee-password")]
            (is (= "pw" password) "Graph Y's write keeps the password graph X saved")
            (is (= "aes-y" aes-key))
            (is (= "pw" password-in-y) "Graph Y's worker reads the password graph X saved"))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest kv-store-keeps-every-key-of-concurrent-writes-test
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-concurrent")]
      (-> (p/let [kv (<kv root-dir)
                  _ (p/all (map #((:set! kv) (str "key-" %) %) (range 10)))
                  kv-reopened (<kv root-dir)
                  values (p/all (map #((:get kv-reopened) (str "key-" %)) (range 10)))]
            (is (= (range 10) values) "Every key written at once is in the file"))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest kv-store-write-leaves-no-temp-files-test
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-tmp")
          kv-path (node-path/join root-dir "kv-store.json")
          posix? (not= "win32" (.-platform js/process))]
      (-> (p/let [kv (<kv root-dir)
                  _ ((:set! kv) "k" "v")
                  _ (when posix? (fs/chmodSync kv-path 8r600))
                  _ ((:set! kv) "k" "updated")]
            (is (not-any? #(re-find #"^\.kv-store\.json\.tmp-" %) (js->clj (fs/readdirSync root-dir)))
                "The write replaced kv-store.json and left no temp file")
            (is (fs/existsSync kv-path))
            (when posix?
              (is (zero? (bit-and 8r077 (.-mode (fs/statSync kv-path))))
                  "Replacing a credentials file keeps it owner-only")))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))))
          (p/finally done)))))

(deftest failed-rename-cleans-up-the-temporary-kv-file
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-rename")
          destination (node-path/resolve root-dir "kv-store.json")
          rename (.-rename fs-promises)
          failure (js/Error. "Injected rename failure")]
      (-> (p/let [kv (<kv root-dir)
                  _ ((:set! kv) "key" "before")
                  _ (set! (.-rename fs-promises)
                          (fn [from to]
                            (if (= destination to) (p/rejected failure) (rename from to))))
                  rejected (-> ((:set! kv) "key" "failed")
                               (p/catch (fn [error] {:error error}))
                               (p/finally #(set! (.-rename fs-promises) rename)))
                  previous ((:get kv) "key")
                  _ (is (identical? failure (:error rejected)))
                  _ (is (= "before" previous))
                  _ (is (not-any? #(re-find #"^\.kv-store\.json\.tmp-" %) (fs/readdirSync root-dir)))
                  _ ((:set! kv) "key" "retry")
                  reopened (<kv root-dir)
                  value ((:get reopened) "key")]
            (is (= "retry" value)))
          (p/catch (fn [e] (is false (str e))))
          (p/finally done)))))

(deftest kv-store-keeps-both-writes-when-a-writer-pauses-before-rename
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-paused")
          destination (node-path/resolve root-dir "kv-store.json")
          rename (.-rename fs-promises)
          pause-first? (atom true)
          paused (p/deferred)
          resume (p/deferred)]
      (set! (.-rename fs-promises)
            (fn [from to]
              (if (and (= destination to) (compare-and-set! pause-first? true false))
                (do (p/resolve! paused true)
                    (p/then resume #(rename from to)))
                (rename from to))))
      (-> (p/let [writer (<kv root-dir)
                  peer (<kv root-dir)
                  [first-write] [((:set! writer) "first" "a")]
                  _ (p/timeout paused 2000)
                  _ (p/delay 5100)
                  [second-write] [((:set! peer) "second" "b")]
                  _ (p/delay 200)
                  peer-value ((:get peer) "second")
                  _ (is (nil? peer-value) "A paused writer still owns the write lock")
                  _ (p/resolve! resume true)
                  _ (p/all [first-write second-write])
                  reopened (<kv root-dir)
                  values (p/all (map (:get reopened) ["first" "second"]))]
            (is (= ["a" "b"] values) "Reopening preserves both acknowledged writes"))
          (p/catch (fn [e] (is false (str e))))
          (p/finally (fn []
                       (set! (.-rename fs-promises) rename)
                       (p/resolve! resume true)
                       (done)))))))

(deftest kv-store-keeps-existing-keys-when-a-write-cannot-read-them
  (async done
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-read-error")
          kv-path (node-path/resolve root-dir "kv-store.json")
          read-file (.-readFile fs-promises)
          failure (doto (js/Error. "Injected read I/O failure") (aset "code" "EIO"))]
      (-> (p/let [writer (<kv root-dir)
                  _ ((:set! writer) "existing" "kept")
                  _ (set! (.-readFile fs-promises)
                          (fn [path & args]
                            (if (= kv-path path)
                              (p/rejected failure)
                              (apply read-file path args))))
                  rejected (-> ((:set! writer) "next" "pending")
                               (p/then (constantly nil))
                               (p/catch (fn [error] {:error error}))
                               (p/finally #(set! (.-readFile fs-promises) read-file)))
                  reopened (<kv root-dir)
                  after-failure (p/all (map (:get reopened) ["existing" "next"]))
                  _ ((:set! writer) "next" "retry")
                  after-retry (p/all (map (:get reopened) ["existing" "next"]))]
            (is (identical? failure (:error rejected)))
            (is (= ["kept" nil] after-failure))
            (is (= ["kept" "retry"] after-retry)))
          (p/catch (fn [e] (is false (str e))))
          (p/finally done)))))

(deftest kv-store-keeps-every-key-of-overlapping-writers-test
  (async done
    ;; Each platform has its own kv-store, as the worker of each graph process
    ;; does, so only the shared SQLite lock orders their writes
    (let [root-dir (node-helper/create-tmp-dir "platform-node-kv-store-writers")
          writer-keys (fn [writer] (map #(str "writer-" writer "-key-" %) (range 5)))]
      (-> (p/let [kvs (p/all (repeatedly 4 #(<kv root-dir)))
                  _ (p/all (for [[writer kv] (map-indexed vector kvs)
                                 k (writer-keys writer)]
                             ((:set! kv) k k)))
                  kv-reopened (<kv root-dir)
                  all-keys (mapcat writer-keys (range 4))
                  values (p/all (map (:get kv-reopened) all-keys))]
            (is (= all-keys values) "Every key of every writer is in the file"))
          (p/catch (fn [e]
                     (is false (str "unexpected error: " e))))
          (p/finally done)))))
