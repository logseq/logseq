(ns logseq.db-sync.snapshot
  (:require [cognitect.transit :as transit]))

(def ^:private transit-w (transit/writer :json))
(def ^:private transit-r (transit/reader :json))
(def ^:private text-decoder (js/TextDecoder.))

(defn- ->uint8
  [data]
  (cond
    (instance? js/Uint8Array data) data
    (instance? js/ArrayBuffer data) (js/Uint8Array. data)
    (string? data) (.encode (js/TextEncoder.) data)
    :else (js/Uint8Array. data)))

(defn encode-rows
  [rows]
  (->uint8 (transit/write transit-w rows)))

(defn decode-rows
  [payload]
  (transit/read transit-r (.decode text-decoder (->uint8 payload))))

(defn framed-reader
  "Read one frame at a time, copying each input byte once regardless of chunk boundaries."
  [max-frame-bytes on-rows]
  (let [header (js/Uint8Array. 4)
        header-view (js/DataView. (.-buffer header))
        target (volatile! header)
        filled (volatile! 0)]
    {:feed! (fn [^js chunk]
              (let [total (.-byteLength chunk)]
                (loop [offset 0]
                  (when (< offset total)
                    (let [^js buffer @target
                          size (.-byteLength buffer)
                          start @filled
                          copied (min (- size start) (- total offset))
                          next-offset (+ offset copied)
                          used (+ start copied)]
                      (.set buffer (.subarray chunk offset next-offset) start)
                      (if (= used size)
                        (do
                          (vreset! filled 0)
                          (if (identical? buffer header)
                            (let [len (.getUint32 header-view 0 false)]
                              (when (> (+ 4 len) max-frame-bytes)
                                (throw (ex-info "snapshot frame too large" {:type ::frame-too-large})))
                              (when (zero? len)
                                (throw (ex-info "empty snapshot frame payload" {})))
                              (vreset! target (js/Uint8Array. len)))
                            (do
                              (vreset! target header)
                              (on-rows (decode-rows buffer)))))
                        (vreset! filled used))
                      (recur next-offset))))))
     :finish! (fn []
                (when (or (pos? @filled) (not (identical? @target header)))
                  (throw (ex-info "incomplete framed buffer" {}))))}))

(defn finalize-framed-buffer
  [buffer]
  (if (nil? buffer)
    []
    (let [rows (volatile! [])
          {:keys [feed! finish!]} (framed-reader (.-byteLength buffer) #(vswap! rows into %))]
      (feed! buffer)
      (finish!)
      @rows)))
