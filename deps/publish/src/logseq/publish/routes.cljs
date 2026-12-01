(ns logseq.publish.routes
  "Handles routing and responses for worker"
  (:require [cljs-bean.core :as bean]
            [clojure.string :as string]
            [logseq.common.authorization :as authorization]
            [logseq.publish.assets :as publish-assets]
            [logseq.publish.common :as publish-common]
            [logseq.publish.index :as publish-index]
            [logseq.publish.model :as publish-model]
            [logseq.publish.render :as publish-render]
            [promesa.core :as p]
            [shadow.resource :as resource]))

(def publish-css (resource/inline "logseq/publish/publish.css"))
(def publish-js (resource/inline "logseq/publish/publish.js"))
(def tabler-ext-js (resource/inline "js/tabler.ext.js"))
;; Should this be used?
;; (def tabler-extension-css (resource/inline "css/tabler-extension.css"))

(def ^:private unlock-form-limit (* 16 1024))

(defn- password-fits-unlock-form?
  [password]
  (and (<= (count password) unlock-form-limit)
       (<= (count (str (js/URLSearchParams. #js {:password password})))
           unlock-form-limit)))

(defn- <read-unlock-form
  [request]
  (p/let [body (when-let [stream (.-body request)]
                (let [reader (.getReader stream)
                      buffer (js/Uint8Array. unlock-form-limit)]
                  (letfn [(<read [offset]
                            (p/let [read-result (.read reader)]
                              (if (.-done read-result)
                                (.decode publish-common/text-decoder (.subarray buffer 0 offset))
                                (let [data (.-value read-result)
                                      end (+ offset (.-byteLength data))]
                                  (if (> end unlock-form-limit)
                                    (p/let [_ (.cancel reader)] nil)
                                    (do
                                      (.set buffer data offset)
                                      (<read end)))))))]
                    (<read 0))))]
    (when (some? body)
      (.get (js/URLSearchParams. body) "password"))))

(defn- <request-password
  [request]
  (if (= "POST" (.-method request))
    (let [content-type (.get (.-headers request) "content-type")]
      (when (= "application/x-www-form-urlencoded" (first (string/split (or content-type "") #";")))
        (<read-unlock-form request)))
    (let [url (js/URL. (.-url request))
          query (.get (.-searchParams url) "password")
          header (.get (.-headers request) "x-publish-password")]
      (or header query))))

(defn- fetch-page-password-hash
  [graph-uuid page-uuid env]
  ;; NOTE: DO stubs from (.get do-ns do-id) are thenable under the
  ;; new cloudflare:workers DurableObject RPC runtime. Binding them
  ;; in (p/let) causes promesa to await them, triggering
  ;; structured-clone of the stub (DataCloneError on RpcPromise).
  ;; Keep stub acquisition in a sync (let).
  (let [^js do-ns (aget env "PUBLISH_META_DO")
        do-id (.idFromName do-ns "index")
        do-stub (.get do-ns do-id)]
    (p/let [resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/password")
                         #js {:method "GET"})]
      (when (.-ok resp)
        (p/let [data (.json resp)]
          (aget data "password_hash"))))))

(defn- check-page-password
  [request graph-uuid page-uuid env]
  (p/let [stored-hash (fetch-page-password-hash graph-uuid page-uuid env)]
    (if (string/blank? stored-hash)
      {:allowed? true :provided? false}
      (p/let [provided (<request-password request)]
        (if (string? provided)
          (p/let [valid? (publish-common/verify-password provided stored-hash)]
            {:allowed? valid? :provided? true :protected? true})
          {:allowed? false :provided? false})))))

(defn- auth-claims
  [request env]
  (p/let [auth-header (.get (.-headers request) "authorization")
          token (when (and auth-header (string/starts-with? auth-header "Bearer "))
                  (subs auth-header 7))
          claims (cond
                   (nil? token) nil
                   :else (authorization/verify-jwt token env))]
    {:claims claims}))

(defn handle-post-pages [request env]
  (-> (p/let [auth-header (.get (.-headers request) "authorization")
              token (when (and auth-header (string/starts-with? auth-header "Bearer "))
                      (subs auth-header 7))
              claims (cond
                       (nil? token) nil
                       :else (authorization/verify-jwt token env))]
        (if (nil? claims)
          (publish-common/unauthorized)
          (p/let [body (.arrayBuffer request)]
            (let [{:keys [content_hash content_length graph page_uuid schema_version block_count created_at] :as meta}
                  (or (publish-common/parse-meta-header request)
                      (publish-common/meta-from-body body))
                  payload (publish-common/read-transit-safe (.decode publish-common/text-decoder body))
                  payload-entities (publish-model/datoms->entities (:datoms payload))
                  page-eid (some (fn [[e entity]]
                                   (when (= (:block/uuid entity) (uuid page_uuid))
                                     e))
                                 payload-entities)
                  page-title (or (:page-title payload)
                                 (get payload "page-title")
                                 (when page-eid
                                   (publish-model/entity->title (get payload-entities page-eid))))
                  blocks (or (:blocks payload)
                             (get payload "blocks"))
                  page-password (or (:page-password payload)
                                    (get payload "page-password"))
                  refs (when (and page-eid page-title)
                         (publish-index/page-refs-from-payload payload page-eid page_uuid page-title graph))
                  tagged-nodes (when (and page-eid page-title)
                                 (publish-index/page-tagged-nodes-from-payload payload page-eid page_uuid page-title graph))]
              (cond
                (not (publish-common/valid-meta? meta))
                (publish-common/bad-request "missing publish metadata")

                (and (string? page-password) (not (password-fits-unlock-form? page-password)))
                (publish-common/json-response {:error "page password is too long"
                                               :code "password-too-long"} 400)

                :else
                ;; NOTE: DO stubs from (.get do-ns do-id) are thenable under the
                ;; new cloudflare:workers DurableObject RPC runtime. Binding them
                ;; in a (p/let) causes promesa to await them, which triggers
                ;; structured-clone of the stub and crashes with
                ;; DataCloneError: Could not serialize object of type "RpcPromise".
                ;; Keep stubs in a sync (let) so promesa never awaits them.
                (let [graph-uuid graph
                      r2-key (str "publish/" graph-uuid "/"
                                  content_hash ".transit")
                      r2 (aget env "PUBLISH_R2")
                      ^js do-ns (aget env "PUBLISH_META_DO")
                      do-id (.idFromName do-ns
                                         (str graph-uuid
                                              ":"
                                              page_uuid))
                      do-stub (.get do-ns do-id)
                      page-tags (or (:page-tags payload)
                                    (get payload "page-tags"))
                      owner-sub (:owner_sub meta)
                      owner-username (:owner_username meta)
                      updated-at (.now js/Date)]
                  (when-not (and owner-sub owner-username)
                    (throw (ex-info "owner sub or username is missing"
                                    {:owner-sub owner-sub
                                     :owner-username owner-username})))
                  (p/let [existing (.head r2 r2-key)
                          _ (when-not existing
                              (.put r2 r2-key body
                                    #js {:httpMetadata #js {:contentType "application/transit+json"}}))
                          short-id (publish-common/short-id-for-page graph-uuid page_uuid)
                          password-hash (when (and (string? page-password)
                                                   (not (string/blank? page-password)))
                                          (publish-common/hash-password page-password))]
                    (let [payload (bean/->js
                                   {:page_uuid page_uuid
                                    :page_title page-title
                                    :page_tags (when page-tags
                                                 (js/JSON.stringify (clj->js page-tags)))
                                    :password_hash password-hash
                                    :graph graph-uuid
                                    :schema_version schema_version
                                    :block_count block_count
                                    :content_hash content_hash
                                    :content_length content_length
                                    :r2_key r2-key
                                    :owner_sub owner-sub
                                    :owner_username owner-username
                                    :created_at created_at
                                    :updated_at updated-at
                                    :short_id short-id
                                    :refs refs
                                    :tagged_nodes tagged-nodes
                                    :blocks (when (seq blocks)
                                              (map (fn [block]
                                                     (assoc block :updated_at updated-at))
                                                   blocks))})
                          body-str (js/JSON.stringify payload)]
                      (p/let [meta-resp (.fetch do-stub "https://publish/pages"
                                                #js {:method "POST"
                                                     :headers #js {"content-type" "application/json"}
                                                     :body body-str})]
                        (if-not (.-ok meta-resp)
                          (publish-common/json-response {:error "metadata store failed"} 500)
                          (let [index-id (.idFromName do-ns "index")
                                index-stub (.get do-ns index-id)]
                            (p/let [_ (.fetch index-stub "https://publish/pages"
                                              #js {:method "POST"
                                                   :headers #js {"content-type" "application/json"}
                                                   :body body-str})]
                              (publish-common/json-response {:page_uuid page_uuid
                                                             :graph_uuid graph-uuid
                                                             :r2_key r2-key
                                                             :short_id short-id
                                                             :short_url (str "/p/" short-id)
                                                             :updated_at (.now js/Date)})))))))))))))
      (p/catch (fn [^js err]
                 (js/console.error "publish:post-pages error"
                                   (some-> err .-name)
                                   (some-> err .-message)
                                   (some-> err .-stack))
                 (publish-common/json-response
                  {:error "internal"}
                  500)))))

(defn handle-tag-page-html [graph-uuid tag-uuid env]
  (if (or (nil? graph-uuid) (nil? tag-uuid))
    (publish-common/bad-request "missing graph uuid or tag uuid")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [tags-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" tag-uuid "/tagged_nodes")
                                #js {:method "GET"})]
      (if-not (.-ok tags-resp)
        (publish-common/not-found)
        (p/let [raw (.json tags-resp)
                tag-items (js->clj (or (aget raw "tagged_nodes") #js [])
                                   :keywordize-keys true)
                tag-title (or (some (fn [item]
                                      (let [title (publish-render/tag-item-val item :tag_title)]
                                        (when (and title (not (string/blank? title)))
                                          title)))
                                    tag-items)
                              tag-uuid)]
          (js/Response.
           (publish-render/render-tag-html graph-uuid tag-uuid tag-title tag-items)
           #js {:headers (publish-common/merge-headers
                          #js {"content-type" "text/html; charset=utf-8"}
                          (publish-common/cors-headers))})))))))

(defn handle-get-page [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        page-uuid (nth parts 3 nil)]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (let [^js do-ns (aget env "PUBLISH_META_DO")
            do-id (.idFromName do-ns (str graph-uuid ":" page-uuid))
            do-stub (.get do-ns do-id)]
        (p/let [meta-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid))]
          (if-not (.-ok meta-resp)
            (handle-tag-page-html graph-uuid page-uuid env)
            (p/let [{:keys [allowed?]} (check-page-password request graph-uuid page-uuid env)]
              (if-not allowed?
                (publish-common/json-response {:error "password required"} 401)
                (p/let [meta (.json meta-resp)
                        etag (aget meta "content_hash")
                        if-none-match (publish-common/normalize-etag (.get (.-headers request) "if-none-match"))]
                  (if (and etag if-none-match (= etag if-none-match))
                    (js/Response. nil #js {:status 304
                                           :headers (publish-common/merge-headers
                                                     #js {:etag etag}
                                                     (publish-common/cors-headers))})
                    (publish-common/json-response (js->clj meta :keywordize-keys true) 200)))))))))))

(defn handle-get-page-transit [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        page-uuid (nth parts 3 nil)]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (let [^js do-ns (aget env "PUBLISH_META_DO")
            do-id (.idFromName do-ns (str graph-uuid ":" page-uuid))
            do-stub (.get do-ns do-id)]
        (p/let [meta-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid))]
          (if-not (.-ok meta-resp)
            (js/Response.
             (publish-render/render-404-html)
             #js {:headers (publish-common/merge-headers
                            #js {"content-type" "text/html; charset=utf-8"}
                            (publish-common/cors-headers))})
            (p/let [{:keys [allowed?]} (check-page-password request graph-uuid page-uuid env)]
              (if-not allowed?
                (publish-common/json-response {:error "password required"} 401)
                (p/let [meta (.json meta-resp)
                        r2-key (aget meta "r2_key")]
                  (if-not r2-key
                    (publish-common/json-response {:error "missing transit"} 404)
                    (p/let [etag (aget meta "content_hash")
                            if-none-match (publish-common/normalize-etag (.get (.-headers request) "if-none-match"))
                            signed-url (when-not (and etag if-none-match (= etag if-none-match))
                                         (publish-common/presign-r2-url r2-key env))]
                      (if (and etag if-none-match (= etag if-none-match))
                        (js/Response. nil #js {:status 304
                                               :headers (publish-common/merge-headers
                                                         #js {:etag etag}
                                                         (publish-common/cors-headers))})
                        (publish-common/json-response {:url signed-url
                                                       :expires_in 300
                                                       :etag etag}
                                                      200)))))))))))))

(defn handle-get-page-refs [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        page-uuid (nth parts 3 nil)]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (p/let [{:keys [allowed?]} (check-page-password request graph-uuid page-uuid env)]
        (if-not allowed?
          (publish-common/json-response {:error "password required"} 401)
          (let [^js do-ns (aget env "PUBLISH_META_DO")
                do-id (.idFromName do-ns "index")
                do-stub (.get do-ns do-id)]
            (p/let [refs-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/refs"))]
              (if-not (.-ok refs-resp)
                (js/Response.
                 (publish-render/render-404-html)
                 #js {:headers (publish-common/merge-headers
                                #js {"content-type" "text/html; charset=utf-8"}
                                (publish-common/cors-headers))})
                (p/let [refs (.json refs-resp)]
                  (publish-common/json-response (js->clj refs :keywordize-keys true) 200))))))))))

(defn handle-get-page-tagged-nodes [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        page-uuid (nth parts 3 nil)]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (p/let [{:keys [allowed?]} (check-page-password request graph-uuid page-uuid env)]
        (if-not allowed?
          (publish-common/json-response {:error "password required"} 401)
          (let [^js do-ns (aget env "PUBLISH_META_DO")
                do-id (.idFromName do-ns "index")
                do-stub (.get do-ns do-id)]
            (p/let [tags-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/tagged_nodes"))]
              (if-not (.-ok tags-resp)
                (publish-common/not-found)
                (p/let [tags (.json tags-resp)]
                  (publish-common/json-response (js->clj tags :keywordize-keys true) 200))))))))))

(defn handle-list-graph-pages-by-uuid [graph-uuid env]
  (if-not graph-uuid
    (publish-common/bad-request "missing graph uuid")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [meta-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid)
                                #js {:method "GET"})]
        (if-not (.-ok meta-resp)
          (js/Response.
           (publish-render/render-404-html)
           #js {:headers (publish-common/merge-headers
                          #js {"content-type" "text/html; charset=utf-8"}
                          (publish-common/cors-headers))})
          (p/let [meta (.json meta-resp)]
            (publish-common/json-response (js->clj meta :keywordize-keys true) 200)))))))

(defn handle-graph-search [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        query (.get (.-searchParams url) "q")]
    (if (or (string/blank? graph-uuid) (string/blank? query))
      (publish-common/bad-request "missing graph uuid or query")
      (let [^js do-ns (aget env "PUBLISH_META_DO")
            do-id (.idFromName do-ns "index")
            do-stub (.get do-ns do-id)]
        (p/let [resp (.fetch do-stub
                             (str "https://publish/search/" graph-uuid
                                  "?q=" (js/encodeURIComponent query))
                             #js {:method "GET"})]
          (if-not (.-ok resp)
            (publish-common/not-found)
            (p/let [data (.json resp)]
              (publish-common/json-response (js->clj data :keywordize-keys true) 200))))))))

(defn handle-graph-html [graph-uuid env]
  (if-not graph-uuid
    (publish-common/bad-request "missing graph uuid")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [meta-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid)
                                #js {:method "GET"})]
        (if-not (.-ok meta-resp)
          (js/Response.
           (publish-render/render-404-html)
           #js {:headers (publish-common/merge-headers
                          #js {"content-type" "text/html; charset=utf-8"}
                          (publish-common/cors-headers))})
          (p/let [meta (.json meta-resp)
                  pages (or (aget meta "pages") #js [])]
            (js/Response.
             (publish-render/render-graph-html graph-uuid pages)
             #js {:headers (publish-common/merge-headers
                            #js {"content-type" "text/html; charset=utf-8"}
                            (publish-common/cors-headers))})))))))

(defn handle-tag-name-json [tag-name env]
  (if-not tag-name
    (publish-common/bad-request "missing tag name")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [resp (.fetch do-stub (str "https://publish/tag/" (js/encodeURIComponent tag-name))
                           #js {:method "GET"})]
        (if-not (.-ok resp)
          (js/Response.
           (publish-render/render-404-html)
           #js {:headers (publish-common/merge-headers
                          #js {"content-type" "text/html; charset=utf-8"}
                          (publish-common/cors-headers))})
          (p/let [data (.json resp)]
            (publish-common/json-response (js->clj data :keywordize-keys true) 200)))))))

(defn handle-tag-name-html [tag-name env]
  (if-not tag-name
    (publish-common/bad-request "missing tag name")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [resp (.fetch do-stub (str "https://publish/tag/" (js/encodeURIComponent tag-name))
                           #js {:method "GET"})]
        (if-not (.-ok resp)
          (js/Response.
           (publish-render/render-404-html)
           #js {:headers (publish-common/merge-headers
                          #js {"content-type" "text/html; charset=utf-8"}
                          (publish-common/cors-headers))})
          (p/let [data (.json resp)
                  rows (or (aget data "tagged_nodes") #js [])
                  title (or tag-name "Tag")]
            (js/Response.
             (publish-render/render-tag-name-html tag-name title rows)
             #js {:headers (publish-common/merge-headers
                            #js {"content-type" "text/html; charset=utf-8"}
                            (publish-common/cors-headers))})))))))

(defn handle-ref-name-json [ref-name env]
  (if-not ref-name
    (publish-common/bad-request "missing ref name")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [resp (.fetch do-stub (str "https://publish/ref/" (js/encodeURIComponent ref-name))
                           #js {:method "GET"})]
        (if-not (.-ok resp)
          (publish-common/not-found)
          (p/let [data (.json resp)]
            (publish-common/json-response (js->clj data :keywordize-keys true) 200)))))))

(defn handle-ref-name-html [ref-name env]
  (if-not ref-name
    (publish-common/bad-request "missing ref name")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          do-id (.idFromName do-ns "index")
          do-stub (.get do-ns do-id)]
      (p/let [resp (.fetch do-stub (str "https://publish/ref/" (js/encodeURIComponent ref-name))
                           #js {:method "GET"})]
        (if-not (.-ok resp)
          (publish-common/not-found)
          (p/let [data (.json resp)
                  rows (or (aget data "pages") #js [])
                  title (or ref-name "Reference")]
            (js/Response.
             (publish-render/render-ref-html "all" ref-name title rows)
             #js {:headers (publish-common/merge-headers
                            #js {"content-type" "text/html; charset=utf-8"}
                            (publish-common/cors-headers))})))))))

(defn handle-list-graph-pages [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)]
    (handle-list-graph-pages-by-uuid graph-uuid env)))

(defn- storage-error [response]
  (if (= 404 (.-status response))
    (publish-common/not-found)
    (publish-common/json-response {:error "publish storage request failed"} (.-status response))))

(defn- delete-page-by-ids
  [env claims graph-uuid page-uuid]
  (let [^js do-ns (aget env "PUBLISH_META_DO")
        page-id (.idFromName do-ns (str graph-uuid ":" page-uuid))
        page-stub (.get do-ns page-id)
        index-id (.idFromName do-ns "index")
        index-stub (.get do-ns index-id)
        url (str "https://publish/pages/" graph-uuid "/" page-uuid)]
    (p/let [metadata (.fetch index-stub url #js {:method "GET"})]
      (if-not (.-ok metadata)
        (storage-error metadata)
        (p/let [page (.json metadata)
                owner (aget page "owner_sub")]
          (if (or (string/blank? owner) (not= owner (aget claims "sub")))
            (publish-common/forbidden)
            (p/let [removed (.fetch page-stub url #js {:method "DELETE"})]
              (if (.-ok removed)
                (.fetch index-stub url #js {:method "DELETE"})
                (storage-error removed)))))))))

(defn handle-delete-page [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)
        page-uuid (nth parts 3 nil)]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (p/let [{:keys [claims]} (auth-claims request env)]
        (if (nil? claims)
          (publish-common/unauthorized)
          (delete-page-by-ids env claims graph-uuid page-uuid))))))

(defn- <with-short-page [env short-id handle-page]
  (if (string/blank? short-id)
    (publish-common/bad-request "missing short id")
    (let [^js do-ns (aget env "PUBLISH_META_DO")
          index (.get do-ns (.idFromName do-ns "index"))]
      (p/let [response (.fetch index (str "https://publish/short/" short-id) #js {:method "GET"})]
        (if-not (.-ok response)
          (storage-error response)
          (p/let [data (.json response)
                  row (aget data "page")
                  graph-id (some-> row (aget "graph_uuid"))
                  page-id (some-> row (aget "page_uuid"))]
            (if (or (string/blank? graph-id) (string/blank? page-id))
              (publish-common/not-found)
              (handle-page graph-id page-id))))))))

(defn handle-delete-graph [request env]
  (let [url (js/URL. (.-url request))
        parts (string/split (.-pathname url) #"/")
        graph-uuid (nth parts 2 nil)]
    (if-not graph-uuid
      (publish-common/bad-request "missing graph uuid")
      (p/let [{:keys [claims]} (auth-claims request env)]
        (if (nil? claims)
          (publish-common/unauthorized)
          (let [^js do-ns (aget env "PUBLISH_META_DO")
                index-id (.idFromName do-ns "index")
                index-stub (.get do-ns index-id)]
            (p/let [list-resp (.fetch index-stub (str "https://publish/pages/" graph-uuid)
                                      #js {:method "GET"})]
              (if-not (.-ok list-resp)
                (publish-common/not-found)
                (p/let [data (.json list-resp)
                        pages (or (aget data "pages") #js [])
                        subject (aget claims "sub")
                        owner-mismatch? (some (fn [page]
                                                (let [owner-sub (aget page "owner_sub")]
                                                  (or (string/blank? owner-sub)
                                                      (not= owner-sub subject))))
                                              (array-seq pages))]
                  (if owner-mismatch?
                    (publish-common/forbidden)
                    (p/let [_ (js/Promise.all
                               (map (fn [page]
                                      (let [page-uuid (aget page "page_uuid")
                                            page-id (.idFromName do-ns (str graph-uuid ":" page-uuid))
                                            page-stub (.get do-ns page-id)]
                                        (.fetch page-stub (str "https://publish/pages/" graph-uuid "/" page-uuid)
                                                #js {:method "DELETE"})))
                                    pages))
                            del-resp (.fetch index-stub (str "https://publish/pages/" graph-uuid)
                                             #js {:method "DELETE"})]
                      (if-not (.-ok del-resp)
                        (publish-common/not-found)
                        (publish-common/json-response {:ok true} 200)))))))))))))

(defn- handle-page-html [request env graph-uuid page-uuid]
  (let [url (js/URL. (.-url request))
        private-headers #js {"cache-control" "private, no-store"
                             "referrer-policy" "no-referrer"}]
    (if (or (nil? graph-uuid) (nil? page-uuid))
      (publish-common/bad-request "missing graph uuid or page uuid")
      (let [^js do-ns (aget env "PUBLISH_META_DO")
            do-id (.idFromName do-ns (str graph-uuid ":" page-uuid))
            do-stub (.get do-ns do-id)
            index-id (.idFromName do-ns "index")
            index-stub (.get do-ns index-id)]
        (p/let [meta-resp (.fetch do-stub (str "https://publish/pages/" graph-uuid "/" page-uuid))]
          (if-not (.-ok meta-resp)
            (p/let [tags-resp (.fetch index-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/tagged_nodes")
                                      #js {:method "GET"})]
              (if (and tags-resp (.-ok tags-resp))
                (p/let [raw (.json tags-resp)
                        tag-items (js->clj (or (aget raw "tagged_nodes") #js [])
                                           :keywordize-keys true)
                        tag-title (or (some (fn [item]
                                              (let [title (publish-render/tag-item-val item :tag_title)]
                                                (when (and title (not (string/blank? title)))
                                                  title)))
                                            tag-items)
                                      page-uuid)]
                  (if (seq tag-items)
                    (js/Response.
                     (publish-render/render-tag-html graph-uuid page-uuid tag-title tag-items)
                     #js {:headers (publish-common/merge-headers
                                    #js {"content-type" "text/html; charset=utf-8"}
                                    (publish-common/cors-headers))})
                    (js/Response.
                     (publish-render/render-not-published-html graph-uuid)
                     #js {:headers (publish-common/merge-headers
                                    #js {"content-type" "text/html; charset=utf-8"}
                                    (publish-common/cors-headers))})))
                (js/Response.
                 (publish-render/render-not-published-html graph-uuid)
                 #js {:headers (publish-common/merge-headers
                                #js {"content-type" "text/html; charset=utf-8"}
                                (publish-common/cors-headers))})))
            (p/let [{:keys [allowed? provided? protected?]} (check-page-password request graph-uuid page-uuid env)]
              (if-not allowed?
                (let [headers (publish-common/merge-headers private-headers (publish-common/cors-headers))]
                  (.set headers "content-type" "text/html; charset=utf-8")
                  (js/Response.
                   (publish-render/render-password-html graph-uuid (.-pathname url) provided?)
                   #js {:status 401 :headers headers}))
                (p/let [meta (.json meta-resp)
                        cacheable? (and (not protected?)
                                        (= "GET" (.-method request))
                                        (nil? (.get (.-searchParams url) "password")))
                        etag (when cacheable? (aget meta "content_hash"))
                        if-none-match (publish-common/normalize-etag (.get (.-headers request) "if-none-match"))
                        refs-resp (.fetch index-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/refs"))
                        refs-json (when (and refs-resp (.-ok refs-resp))
                                    (p/let [raw (.json refs-resp)]
                                      (js->clj raw :keywordize-keys false)))
                        tags-resp (.fetch index-stub (str "https://publish/pages/" graph-uuid "/" page-uuid "/tagged_nodes")
                                          #js {:method "GET"})
                        tagged-nodes (when (and tags-resp (.-ok tags-resp))
                                       (p/let [raw (.json tags-resp)]
                                         (js->clj (or (aget raw "tagged_nodes") #js [])
                                                  :keywordize-keys true)))
                        r2 (aget env "PUBLISH_R2")
                        object (.get r2 (aget meta "r2_key"))]
                  (if (and etag if-none-match (= etag if-none-match))
                    (js/Response. nil #js {:status 304
                                           :headers (publish-common/merge-headers
                                                     #js {:etag etag
                                                          "cache-control" "public, max-age=300, must-revalidate"}
                                                     (publish-common/cors-headers))})
                    (if-not object
                      (publish-common/json-response {:error "missing transit blob"} 404)
                      (p/let [buffer (.arrayBuffer object)
                              transit (.decode publish-common/text-decoder buffer)]
                        (let [headers (publish-common/merge-headers
                                       (if cacheable?
                                         #js {"cache-control" "public, max-age=300, must-revalidate"}
                                         private-headers)
                                       (publish-common/cors-headers))]
                          (.set headers "content-type" "text/html; charset=utf-8")
                          (when etag
                            (.set headers "etag" etag))
                          (js/Response.
                           (publish-render/render-page-html transit page-uuid refs-json tagged-nodes)
                           #js {:headers headers}))))))))))))))

(defn ^:large-vars/cleanup-todo handle-fetch [request env]
  (let [url (js/URL. (.-url request))
        path (.-pathname url)
        method (.-method request)]
    (cond
      (= method "OPTIONS")
      (js/Response. nil #js {:status 204 :headers (publish-common/cors-headers)})

      (and (= path "/static/publish.css") (= method "GET"))
      (js/Response.
       publish-css
       #js {:headers (publish-common/merge-headers
                      #js {"content-type" "text/css; charset=utf-8"
                           "cache-control" "public, max-age=31536000, immutable"}
                      (publish-common/cors-headers))})

      (and (= path "/static/publish.js") (= method "GET"))
      (js/Response.
       publish-js
       #js {:headers (publish-common/merge-headers
                      #js {"content-type" "text/javascript; charset=utf-8"
                           "cache-control" "public, max-age=31536000, immutable"}
                      (publish-common/cors-headers))})

      (and (= path "/static/tabler.ext.js") (= method "GET"))
      (js/Response.
       tabler-ext-js
       #js {:headers (publish-common/merge-headers
                      #js {"content-type" "text/javascript; charset=utf-8"
                           "cache-control" "public, max-age=31536000, immutable"}
                      (publish-common/cors-headers))})

      (and (= path "/") (= method "GET"))
      (js/Response.
       (publish-render/render-home-html)
       #js {:headers (publish-common/merge-headers
                      #js {"content-type" "text/html; charset=utf-8"
                           "cache-control" "public, max-age=31536000, immutable"}
                      (publish-common/cors-headers))})

      (and (string/starts-with? path "/page/") (contains? #{"GET" "POST"} method))
      (let [parts (string/split path #"/")]
        (handle-page-html request env (nth parts 2 nil) (nth parts 3 nil)))

      (and (= path "/assets") (= method "POST"))
      (publish-assets/handle-post-asset request env)

      (and (= path "/pages") (= method "POST"))
      (handle-post-pages request env)

      (and (string/starts-with? path "/search/") (= method "GET"))
      (handle-graph-search request env)

      (and (string/starts-with? path "/graph/") (= method "GET"))
      (let [parts (string/split path #"/")
            graph-uuid (nth parts 2 nil)]
        (if (= (nth parts 3 nil) "json")
          (handle-list-graph-pages-by-uuid graph-uuid env)
          (handle-graph-html graph-uuid env)))

      (and (string/starts-with? path "/tag/") (= method "GET"))
      (let [parts (string/split path #"/")
            raw-name (nth parts 2 nil)
            tag-name (when raw-name
                       (js/decodeURIComponent raw-name))]
        (if (= (nth parts 3 nil) "json")
          (handle-tag-name-json tag-name env)
          (handle-tag-name-html tag-name env)))

      (and (string/starts-with? path "/ref/") (= method "GET"))
      (let [parts (string/split path #"/")
            raw-name (nth parts 2 nil)
            ref-name (when raw-name
                       (js/decodeURIComponent raw-name))]
        (if (= (nth parts 3 nil) "json")
          (handle-ref-name-json ref-name env)
          (handle-ref-name-html ref-name env)))

      (and (string/starts-with? path "/asset/") (= method "GET"))
      (let [parts (string/split path #"/")
            graph-uuid (nth parts 2 nil)
            file-name (nth parts 3 nil)]
        (if (or (string/blank? graph-uuid) (string/blank? file-name))
          (publish-common/bad-request "missing asset id")
          (let [ext-idx (string/last-index-of file-name ".")
                asset-uuid (when (and ext-idx (pos? ext-idx))
                             (subs file-name 0 ext-idx))
                asset-type (when (and ext-idx (pos? ext-idx))
                             (subs file-name (inc ext-idx)))]
            (if (or (string/blank? asset-uuid) (string/blank? asset-type))
              (publish-common/bad-request "invalid asset id")
              (p/let [r2 (aget env "PUBLISH_R2")
                      r2-key (str "publish/assets/" graph-uuid "/" asset-uuid "." asset-type)
                      ^js object (.get r2 r2-key)]
                (if-not object
                  (publish-common/not-found)
                  (let [headers (publish-common/merge-headers
                                 #js {"content-type" (or (some-> object .-httpMetadata .-contentType)
                                                         (publish-assets/asset-content-type asset-type))
                                      "cache-control" "public, max-age=31536000, immutable"}
                                 (publish-common/cors-headers))]
                    (js/Response. (.-body object)
                                  #js {:headers headers}))))))))

      (and (or (string/starts-with? path "/p/") (string/starts-with? path "/s/"))
           (contains? #{"GET" "POST" "DELETE"} method))
      (let [short-id (subs path 3)]
        (if (= method "DELETE")
          (p/let [{:keys [claims]} (auth-claims request env)]
            (if claims
              (<with-short-page env short-id #(delete-page-by-ids env claims %1 %2))
              (publish-common/unauthorized)))
          (<with-short-page env short-id
                            (fn [graph-id page-id]
                              (handle-page-html request env graph-id page-id)))))

      (and (string/starts-with? path "/u/") (= method "GET"))
      (let [parts (string/split path #"/")
            username (nth parts 2 nil)]
        (if (string/blank? username)
          (publish-common/bad-request "missing username")
          (let [^js do-ns (aget env "PUBLISH_META_DO")
                index-id (.idFromName do-ns "index")
                index-stub (.get do-ns index-id)]
            (p/let [resp (.fetch index-stub (str "https://publish/user/" username)
                                 #js {:method "GET"})]
              (if-not (.-ok resp)
                (publish-common/not-found)
                (p/let [data (.json resp)
                        user (aget data "user")
                        rows (or (aget data "pages") #js [])]
                  (js/Response.
                   (publish-render/render-user-html username user rows)
                   #js {:headers (publish-common/merge-headers
                                  #js {"content-type" "text/html; charset=utf-8"}
                                  (publish-common/cors-headers))})))))))

      (and (string/starts-with? path "/pages/") (= method "GET"))
      (let [parts (string/split path #"/")]
        (cond
          (= (count parts) 3) (handle-list-graph-pages request env)
          (= (nth parts 4 nil) "transit") (handle-get-page-transit request env)
          (= (nth parts 4 nil) "refs") (handle-get-page-refs request env)
          (= (nth parts 4 nil) "tagged_nodes") (handle-get-page-tagged-nodes request env)
          :else (handle-get-page request env)))

      (and (string/starts-with? path "/pages/") (= method "DELETE"))
      (let [parts (string/split path #"/")]
        (if (= (count parts) 3)
          (handle-delete-graph request env)
          (handle-delete-page request env)))

      :else
      (js/Response.
       (publish-render/render-404-html)
       #js {:status 404
            :headers (publish-common/merge-headers
                      #js {"content-type" "text/html; charset=utf-8"}
                      (publish-common/cors-headers))}))))
