(ns frontend.util.url
  "Util fns related to protocol url"
  (:require [clojure.string :as string]
            [frontend.config :as config]
            [frontend.util.repo :as repo-util]))

;; Keep same as electron/electron.core
(def LSP_SCHEME "logseq")

;; Keep same as electron/electron.url
(def encode js/encodeURI)
(def encode-param js/encodeURIComponent)

(defn get-local-repo-identifier
  [repo]
  (let [repo-name (repo-util/get-repo-name repo)]
    (repo-util/get-short-repo-name repo-name)))

(defn get-repo-id-url
  "Get Logseq protocol URL, w/o param (v0.1).
   host: set to `nil` for local graph
   protocol?: if true, returns URL with protocol prefix"
  ([host action repo-identifier]
   (get-repo-id-url host action repo-identifier true))
  ([host action repo-identifier protocol?]
   (str (when protocol? (str LSP_SCHEME "://"))
        (when host (str host "/"))
        action "/"
        (encode repo-identifier))))

(defn get-logseq-graph-url
  "The URL represents an graph, for example:
   logseq://graph/abc
   Ensure repo is valid before hand.
   host: set to `nil` for local graph
   protocol?: if true, returns URL with protocol prefix"
  ([host repo]
   (get-logseq-graph-url host repo true))
  ([host repo protocol?]
   (let [repo-identifier (if host
                           repo ;; resolve remote repo identifier here
                           (get-local-repo-identifier repo))]
     (get-repo-id-url host "graph" repo-identifier protocol?))))

(defn get-logseq-graph-uuid-url
  "The URL represents an entity in graph with uuid, for example:
   logseq://graph/abc?block-id=<uuid>
   Ensure repo and uuid are valid before hand.
   host: set to `nil` for local graph
   protocol?: if true, returns URL with protocol prefix"
  ([host repo uuid]
   (get-logseq-graph-uuid-url host repo uuid true))
  ([host repo uuid protocol?]
   (str (get-logseq-graph-url host repo protocol?)
        "?block-id=" uuid)))

(defn- strip-trailing-slash
  [s]
  (string/replace s #"/+$" ""))

(defn- present-url-part?
  [v]
  (and (string? v) (not (string/blank? v))))

(defn- required-url-part!
  [k v]
  (when-not (present-url-part? v)
    (throw (js/Error. (str "Missing " (name k)))))
  v)

(defn get-logseq-web-page-url
  "Canonical web URL for a page. Page routes must always carry `graph-id`.

   Uses a hash route so the URL loads the SPA (fragment routing). Path routes
   such as `/page/...` 404 on app.logseq.com."
  [app-base-url graph-id page-id]
  (str (strip-trailing-slash (required-url-part! :app-base-url app-base-url))
       "/#/page/" (encode-param (required-url-part! :page-id page-id))
       "?graph-id=" (encode-param (required-url-part! :graph-id graph-id))))

(defn get-logseq-web-block-url
  "Canonical web URL for a block. Block routes must always carry `graph-id`.

   Emits the page hash route with the block UUID. `/block/:id` is not a router
   path, so `/#/block/...` 404s on same-tab fragment navigation. Incoming
   `/block/...` URLs are still parsed by `parse-web-url-target`."
  [app-base-url graph-id block-id]
  (required-url-part! :block-id block-id)
  (get-logseq-web-page-url app-base-url graph-id block-id))

(def ^:private local-graph-id-prefix
  "Prefix for local-only graph UUIDs written at graph creation.
  Matches `logseq.db.sqlite.create-graph` and `frontend.worker.handler.graph`."
  "00000000-")

(defn local-graph-id?
  "True when `graph-id` is a local-only graph UUID (`00000000-` prefix)."
  [graph-id]
  (and (string? graph-id)
       (string/starts-with? graph-id local-graph-id-prefix)))

(defn- shareable-cloud-graph-id?
  "True when `graph-id` identifies a graph that exists on Logseq Cloud.
  Local graphs and graphs on a self-hosted sync server have no identity at
  app.logseq.com, so they must not copy web URLs."
  [graph-id]
  (and (present-url-part? graph-id)
       (not (local-graph-id? graph-id))
       (nil? (config/get-custom-sync-server-url))))

(defn entity-url-for-copy
  "URL to put on the clipboard for a page or block.

  Use the canonical web URL only for graphs on Logseq Cloud. Local graphs
  (`00000000-` ids) and graphs on a self-hosted sync server copy a desktop
  `logseq://` URL. Returns nil when neither identity is available."
  [app-base-url graph-id repo entity-id kind]
  (cond
    (shareable-cloud-graph-id? graph-id)
    (case kind
      :page (get-logseq-web-page-url app-base-url graph-id entity-id)
      :block (get-logseq-web-block-url app-base-url graph-id entity-id))

    (present-url-part? repo)
    (get-logseq-graph-uuid-url nil repo entity-id)))

(defn- route-from-path-parts
  [path-parts]
  (case (first path-parts)
    "page" (when-let [page-id (second path-parts)]
             {:to :page
              :page-id (js/decodeURIComponent page-id)})
    "block" (when-let [block-id (second path-parts)]
              {:to :block
               :block-id (js/decodeURIComponent block-id)})
    nil))

(defn- path-parts
  [path]
  (->> (string/split path #"/")
       (remove string/blank?)
       vec))

(defn- hash-route-url
  [parsed-url]
  (let [hash (.-hash parsed-url)]
    (when (string/starts-with? hash "#/")
      (js/URL. (subs hash 1) "https://logseq.com"))))

(defn parse-web-url-target
  [url]
  (let [parsed-url (js/URL. url "https://logseq.com")
        hash-url (hash-route-url parsed-url)
        graph-id (or (some-> hash-url .-searchParams (.get "graph-id"))
                     (.get (.-searchParams parsed-url) "graph-id"))
        graph-identifier (when (string/blank? graph-id)
                           (or (some-> hash-url .-searchParams (.get "graph"))
                               (.get (.-searchParams parsed-url) "graph")))
        route (or (some-> hash-url .-pathname path-parts route-from-path-parts)
                  (route-from-path-parts (path-parts (.-pathname parsed-url))))]
    (cond-> {}
      (not (string/blank? graph-id))
      (assoc :graph-id graph-id)

      (not (string/blank? graph-identifier))
      (assoc :graph-identifier graph-identifier)

      route
      (assoc :route route))))
