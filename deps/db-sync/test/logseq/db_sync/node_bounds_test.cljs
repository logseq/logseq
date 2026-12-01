(ns logseq.db-sync.node-bounds-test
  (:require ["fs" :as fs]
            ["os" :as os]
            ["path" :as node-path]
            [cljs.test :refer [async deftest is]]
            [logseq.common.authorization :as authorization]
            [logseq.db-sync.node.assets :as assets]
            [logseq.db-sync.node.rate-limit :as rate-limit]
            [logseq.db-sync.node.server :as node-server]
            [logseq.db-sync.worker.handler.assets :as assets-handler]
            [promesa.core :as p]))

(defn- jwt-part [m]
  (.toString (js/Buffer.from (.stringify js/JSON (clj->js m))) "base64url"))

(defn- unsigned-jwt [kid]
  (str (jwt-part {:alg "RS256" :typ "JWT" :kid kid})
       "."
       (jwt-part {:iss "https://issuer.test"
                  :aud "web-client"
                  :exp (+ (js/Math.floor (/ (.now js/Date) 1000)) 3600)
                  :sub "u1"})
       ".sig"))

(defn- jwks-cache-atom []
  @#'authorization/*jwks-cache)

(defn- reset-jwks-cache! []
  (reset! (jwks-cache-atom) {:url nil :keys nil :fetched-at 0}))

(defn- jwks-env []
  #js {"COGNITO_ISSUER" "https://issuer.test"
       "COGNITO_CLIENT_ID" "web-client"
       "COGNITO_JWKS_URL" "https://jwks.test/keys"})

(defn- mock-jwks
  ([]
   (mock-jwks "real-kid"))
  ([kid]
   #js {:ok true
        :json (fn []
                (js/Promise.resolve #js {:keys #js [#js {"kid" kid}]}))}))

(defn- install-fetch! [f]
  (let [original (.-fetch js/globalThis)]
    (aset js/globalThis "fetch" f)
    original))

(defn- verify-error-message [token env]
  (-> (authorization/verify-jwt token env)
      (p/then (fn [_] "verified"))
      (p/catch (fn [e] (or (ex-message e) (.-message e))))))

(defn- finish-async
  "Keep the Node event loop alive until `p` settles, then call `done`.

  Promesa thenables are not always native Promises; wrapping here prevents
  the suite from exiting 0 while later tests still have work queued."
  [done restore! p]
  (-> (js/Promise.resolve p)
      (.catch (fn [error]
                (is false (str error))
                nil))
      (.finally (fn []
                  (-> (js/Promise.resolve (restore!))
                      (.catch (fn [error]
                                (is false (str error))
                                nil))
                      (.finally (fn [] (done))))))))

(defn- temp-dir []
  (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-bounds-")))

(defn- <stream-bytes [body]
  (p/let [buf (.arrayBuffer (js/Response. body))]
    (js/Uint8Array. buf)))

(deftest unknown-kid-does-not-force-jwks-refetch-while-cache-is-fresh
  (async done
         (let [fetch-count (atom 0)
               env (jwks-env)
               original (install-fetch!
                         (fn [_url]
                           (swap! fetch-count inc)
                           (js/Promise.resolve (mock-jwks))))]
           (reset-jwks-cache!)
           (finish-async
            done
            #(aset js/globalThis "fetch" original)
            (p/let [first-error (verify-error-message (unsigned-jwt "kid-a") env)
                    after-first @fetch-count
                    second-error (verify-error-message (unsigned-jwt "kid-b") env)
                    after-second @fetch-count]
              (is (= "kid" first-error))
              (is (= "kid" second-error))
              (is (= 1 after-first)
                  "empty cache fetches JWKS once, then skips the forced refetch")
              (is (= 1 after-second)
                  "a second unknown kid must not fetch again"))))))

(deftest unknown-kid-force-refetches-after-the-minimum-interval
  (async done
         (let [fetch-count (atom 0)
               env (jwks-env)
               original (install-fetch!
                         (fn [_url]
                           (swap! fetch-count inc)
                           (js/Promise.resolve (mock-jwks))))]
           (reset-jwks-cache!)
           (finish-async
            done
            #(aset js/globalThis "fetch" original)
            (p/let [_ (verify-error-message (unsigned-jwt "kid-a") env)
                    _ (swap! (jwks-cache-atom)
                             assoc :fetched-at 0)
                    after-wait (verify-error-message (unsigned-jwt "kid-b") env)]
              (is (= "kid" after-wait))
              (is (= 2 @fetch-count)
                  "legitimate rotation can still force-refresh after the interval"))))))

(deftest jwks-fetch-timeout-becomes-a-jwks-error
  (async done
         (let [env (jwks-env)
               timeout-ms (atom [])
               original-timeout (.-timeout js/AbortSignal)
               original (install-fetch!
                         (fn [_url ^js opts]
                           (is (some? (aget opts "signal")))
                           (js/Promise.reject
                            (js/DOMException. "The operation was aborted." "AbortError"))))]
           (reset-jwks-cache!)
           (set! (.-timeout js/AbortSignal)
                 (fn [ms]
                   (swap! timeout-ms conj ms)
                   (let [controller (js/AbortController.)]
                     (.abort controller)
                     (.-signal controller))))
           (finish-async
            done
            (fn []
              (set! (.-timeout js/AbortSignal) original-timeout)
              (aset js/globalThis "fetch" original))
            (p/let [message (verify-error-message (unsigned-jwt "kid-a") env)]
              (is (= [5000] @timeout-ms)
                  "forced JWKS fetches use a 5s AbortSignal timeout")
              (is (= "jwks" message)))))))

(deftest token-bucket-limiter-enforces-per-key-burst-and-refill
  (async done
         (let [^js limiter (rate-limit/token-bucket-limiter 2 0.001)]
           (finish-async
            done
            (fn [])
            (p/let [a (.limit limiter #js {:key "pat-1"})
                    b (.limit limiter #js {:key "pat-1"})
                    c (.limit limiter #js {:key "pat-1"})
                    other (.limit limiter #js {:key "pat-2"})]
              (is (true? (aget a "success")))
              (is (true? (aget b "success")))
              (is (false? (aget c "success")))
              (is (true? (aget other "success")))
              (p/let [_ (js/Promise. (fn [resolve] (js/setTimeout resolve 5)))
                      d (.limit limiter #js {:key "pat-1"})]
                (is (true? (aget d "success")))))))))

(deftest node-server-wires-cloudflare-matching-semantic-limiters
  (async done
         (let [stop-server! (atom nil)]
           (finish-async
            done
            (fn []
              (when-let [stop! @stop-server!]
                (stop!)))
            (p/let [{:keys [env stop!]} (node-server/start!
                                         {:port 0
                                          :data-dir (str "tmp/db-sync-node-bounds-limiter/" (random-uuid))})
                    _ (reset! stop-server! stop!)
                    ^js read (aget env "SEMANTIC_READ_RATE_LIMITER")
                    ^js write (aget env "SEMANTIC_WRITE_RATE_LIMITER")
                    allowed (.limit read #js {:key "pat-1:read"})
                    results (p/loop [n 0 latest nil]
                              (if (= n (inc rate-limit/semantic-read-limit))
                                latest
                                (p/let [next (.limit read #js {:key "burst:read"})]
                                  (p/recur (inc n) next))))]
              (is (fn? (.-limit read)))
              (is (fn? (.-limit write)))
              (is (true? (aget allowed "success")))
              (is (false? (aget results "success"))
                  "the 121st read in one window is rejected"))))))

(deftest asset-get-streams-and-respects-max-asset-size
  (async done
         (let [dir (temp-dir)
               bucket (assets/make-bucket dir)
               payload (js/Uint8Array. #js [9 8 7 6])
               orig-create-read-stream (.-createReadStream fs)
               stream-paths (atom [])]
           (set! (.-createReadStream fs)
                 (fn [path opts]
                   (swap! stream-paths conj path)
                   (if (some? opts)
                     (orig-create-read-stream path opts)
                     (orig-create-read-stream path))))
           (finish-async
            done
            (fn []
              (set! (.-createReadStream fs) orig-create-read-stream)
              (.rmSync fs dir #js {:recursive true :force true}))
            (p/let [_ (.put bucket "graph/a.bin" payload #js {})
                    stored (.get bucket "graph/a.bin")
                    body (.-body stored)
                    stored-bytes (<stream-bytes body)
                    original-max assets/max-asset-size
                    oversized (do
                                (set! assets/max-asset-size 2)
                                (-> (.get bucket "graph/a.bin")
                                    (p/finally (fn []
                                                 (set! assets/max-asset-size original-max)))))]
              (is (instance? js/ReadableStream body))
              (is (= 4 (.-size stored)))
              (is (= 4 (.-byteLength stored-bytes)))
              (is (= 9 (aget stored-bytes 0)))
              (is (= 6 (aget stored-bytes 3)))
              (is (nil? oversized)
                  "oversized files are not opened for download")
              (is (= 1 (count @stream-paths))))))))

(deftest node-asset-handler-does-not-buffer-stream-bodies
  (async done
         (let [payload (js/Uint8Array. #js [1 2 3 4])
               stream (js/ReadableStream.
                       #js {:start (fn [controller]
                                     (.enqueue controller payload)
                                     (.close controller))})]
           (finish-async
            done
            (fn [])
            (p/let [out (#'assets-handler/<body-with-known-length stream 4)]
              (is (identical? stream out)))))))
