(ns logseq.publish.assets
  "Handles publishing assets"
  (:require [clojure.string :as string]
            [logseq.common.authorization :as authorization]
            [logseq.publish.common :as publish-common]
            [promesa.core :as p]))

(defn asset-content-type [ext]
  (case (string/lower-case (or ext ""))
    ("png") "image/png"
    ("jpg" "jpeg") "image/jpeg"
    ("gif") "image/gif"
    ("webp") "image/webp"
    ("svg") "image/svg+xml"
    ("bmp") "image/bmp"
    ("avif") "image/avif"
    ("jxl") "image/jxl"
    ("mp4") "video/mp4"
    ("webm") "video/webm"
    ("mov") "video/quicktime"
    ("mp3") "audio/mpeg"
    ("wav") "audio/wav"
    ("ogg") "audio/ogg"
    ("pdf") "application/pdf"
    "application/octet-stream"))

(defn parse-asset-meta-header [request]
  (let [meta-header (.get (.-headers request) "x-asset-meta")]
    (when meta-header
      (try
        (publish-common/normalize-meta (js/JSON.parse meta-header))
        (catch :default _
          nil)))))

(defn- asset-storage-key [graph-uuid asset-uuid asset-type]
  (str "publish/assets/" graph-uuid "/" asset-uuid "." asset-type))

(defn <get-asset [env graph-uuid asset-uuid asset-type]
  (let [r2 (aget env "PUBLISH_R2")
        <get-object (fn [id] (.get r2 (asset-storage-key graph-uuid id asset-type)))]
    (p/let [^js exact (<get-object asset-uuid)
            ;; Published HTML can request these variants even if the
            ;; publisher only had an original to upload.
            original-id (when (and (nil? exact)
                                   (contains? #{"png" "jpg" "jpeg" "webp"}
                                              (string/lower-case asset-type)))
                          (second (re-matches #"([^@]+)@(?:1024|1600)" asset-uuid)))
            ^js object (if original-id (<get-object original-id) exact)]
      (if-not object
        (publish-common/not-found)
        (let [headers (publish-common/merge-headers
                       #js {"content-type" (or (some-> object .-httpMetadata .-contentType)
                                               (asset-content-type asset-type))
                            ;; A later publish can supply the real variant.
                            "cache-control" (if original-id "no-store" "public, max-age=31536000, immutable")}
                       (publish-common/cors-headers))]
          (js/Response. (.-body object) #js {:headers headers}))))))

(defn handle-post-asset [request env]
  (p/let [auth-header (.get (.-headers request) "authorization")
          token (when (and auth-header (string/starts-with? auth-header "Bearer "))
                  (subs auth-header 7))
          claims (cond
                   (nil? token) nil
                   :else (authorization/verify-jwt token env))]
    (if (nil? claims)
      (publish-common/unauthorized)
      (let [meta (parse-asset-meta-header request)
            graph-uuid (get meta :graph)
            asset-uuid (get meta :asset_uuid)
            asset-type (get meta :asset_type)
            checksum (get meta :checksum)]
        (if (or (nil? meta) (string/blank? graph-uuid) (string/blank? asset-uuid) (string/blank? asset-type))
          (publish-common/bad-request "missing asset metadata")
          (p/let [body (.arrayBuffer request)
                  r2 (aget env "PUBLISH_R2")
                  r2-key (asset-storage-key graph-uuid asset-uuid asset-type)
                  ^js existing (.head r2 r2-key)
                  existing-checksum (when existing
                                      (when-let [meta (.-customMetadata existing)]
                                        (aget meta "checksum")))
                  content-type (or (get meta :content_type)
                                   (asset-content-type asset-type))
                  put? (not (and existing-checksum checksum (= existing-checksum checksum)))
                  _ (when put?
                      (.put r2 r2-key body
                            #js {:httpMetadata #js {:contentType content-type}
                                 :customMetadata #js {:checksum (or checksum "")
                                                      :owner_sub (aget claims "sub")}}))]
            (publish-common/json-response {:asset_uuid asset-uuid
                                           :graph_uuid graph-uuid
                                           :asset_type asset-type
                                           :asset_url (str "/asset/" graph-uuid "/" asset-uuid "." asset-type)})))))))
