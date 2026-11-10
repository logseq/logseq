(ns ^:no-doc frontend.handler.assets
  (:require [clojure.string :as string]
            [frontend.config :as config]
            [frontend.fs :as fs]
            [frontend.state :as state]
            [frontend.util :as util]
            [lambdaisland.glogi :as log]
            [logseq.common.config :as common-config]
            [logseq.common.path :as path]
            [logseq.common.util :as common-util]
            [logseq.db.frontend.asset :as db-asset]
            [medley.core :as medley]
            [promesa.core :as p]))

(defn exceed-limit-size?
  [^js file]
  (> (.-size file) common-config/max-asset-size))

(defn alias-enabled?
  []
  (and (util/electron?)
       (:assets/alias-enabled? (state/get-state))))

(defn clean-path-prefix
  [path]
  (when (string? path)
    (string/replace-first path #"^[.\/\\]*(assets)[\/\\]+" "")))

(defn check-alias-path?
  [path]
  (and (string? path)
       (some-> path
               (clean-path-prefix)
               (string/starts-with? "@"))))

(defn get-alias-dirs
  []
  (:assets/alias-dirs (state/get-state)))

(defn get-alias-by-dir
  [dir]
  (when-let [alias-dirs (and (alias-enabled?) (seq (get-alias-dirs)))]
    (medley/find-first #(= dir (:dir (second %1)))
                       (medley/indexed alias-dirs))))

(defn get-alias-by-name
  [name]
  (when-let [alias-dirs (and (alias-enabled?) (seq (get-alias-dirs)))]
    (medley/find-first #(= name (:name (second %1)))
                       (medley/indexed alias-dirs))))

(defn get-area-block-asset-url
  "Returns asset url for an area block used by pdf assets. This lives in this ns
  because it is used by this dep and needs to be independent from the frontend app"
  [block]
  (when-let [image (:logseq.property.pdf/hl-image block)]
    (str "./assets/" (:block/uuid image) ".png")))

(defn- windows-drive-absolute-path?
  [path]
  (and (string? path)
       (boolean (re-find #"^[A-Za-z]:[\/\\]" path))))

(defn- protect-windows-drive-in-assets-path
  [path]
  (cond-> path
    (windows-drive-absolute-path? path)
    (string/replace-first #":" "/logseq__colon/")))

(defn asset-protocol-url->media-url
  [url]
  (if (and (common-config/local-protocol-asset? url)
           (not (util/electron?)))
    (-> url
        (common-config/remove-asset-protocol)
        (string/replace-first "/logseq__colon/" ":/"))
    url))

(defn resolve-asset-real-path-url
  [repo rpath]
  (when-let [rpath (and (string? rpath)
                        (string/replace rpath #"^[.\/\\]+" ""))]
    (if config/publishing?
      (str "./" rpath)
      (let [ret (let [rpath (if-not (string/starts-with? rpath common-config/local-assets-dir)
                              (path/path-join common-config/local-assets-dir rpath)
                              rpath)
                      encoded-chars? (boolean (re-find #"(?i)%[0-9a-f]{2}" rpath))
                      rpath (if encoded-chars? (js/decodeURI rpath) rpath)
                      graph-root (config/get-repo-dir repo)
                      graph-root (if (util/electron?)
                                   (protect-windows-drive-in-assets-path graph-root)
                                   graph-root)
                      has-schema? (string/starts-with? graph-root "file:")
                      protocol (if (util/electron?) "assets:" "file:")]
                  (if has-schema?
                    (path/path-join graph-root rpath)
                    (path/prepend-protocol protocol (path/path-join graph-root rpath))))]
        ret))))

(defn normalize-asset-resource-url
  "try to convert resource file to url asset link"
  [path]
  (let [windows-drive-path? (windows-drive-absolute-path? path)
        protocol-link? (and (not windows-drive-path?)
                            (common-config/protocol-path? path))]
    (cond
      protocol-link?
      path

      ;; BUG: avoid double encoding from PDF assets
      (or (path/absolute? path)
          windows-drive-path?)
      (let [protocol (if (util/electron?) "assets://" "file://")
            path (if (util/electron?)
                   (protect-windows-drive-in-assets-path path)
                   path)]
        (if (boolean (re-find #"(?i)%[0-9a-f]{2}" path)) ;; has encoded chars?
          ;; Incoming path might be already URL encoded. from PDF assets
          (path/path-join protocol (common-util/safe-decode-uri-component path))
          (path/path-join protocol path)))

      :else ;; relative path or alias path
      (some-> (resolve-asset-real-path-url (state/get-current-repo) path)
              (common-util/safe-decode-uri-component)))))

(defn- encode-iframe-path-segment
  [segment]
  (let [escaped (string/replace segment #"%(?![0-9a-fA-F]{2})" "%25")
        decoded (try
                  (js/decodeURIComponent escaped)
                  ;; Invalid escapes represent literal filename characters.
                  (catch :default _ segment))]
    (js/encodeURIComponent decoded)))

(defn local-file-iframe-src->assets-url
  "Return an assets URL for a file or graph-relative asset `src`, or nil.

  Preserve URL parameters and fragments, and encode filesystem path segments
  once for the Electron assets protocol."
  [src]
  (when (string? src)
    (when-let [url (try
                     (cond
                       (re-find #"(?i)^file:" src)
                       (js/URL. src)

                       (re-find #"^(?:\./|\.\./)*assets/" src)
                       (when-let [repo-dir (some-> (state/get-current-repo) config/get-repo-dir)]
                         (js/URL. (string/replace-first src #"^[./]+" "")
                                  (str (path/prepend-protocol "file:" repo-dir) "/"))))
                     (catch :default _ nil))]
      (let [pathname (string/replace-first (.-pathname url)
                                           #"^/([A-Za-z]):/" "/$1/logseq__colon/")
            encoded-path (string/replace pathname #"[^/]+" encode-iframe-path-segment)]
        (str "assets://" (.-host url) encoded-path (.-search url) (.-hash url))))))

(defn file-url->assets-url
  "Wraps a `file:` URL for native resolution by the Electron assets protocol."
  [src]
  (when (and (string? src) (re-find #"(?i)^file:" src))
    (when-let [^js url (try (js/URL. src) (catch :default _ nil))]
      (let [file-url (str "file://" (.-host url) (.-pathname url))]
        (str common-config/local-file-asset-prefix "/" (js/encodeURIComponent file-url)
             (.-search url) (.-hash url))))))

(defn <make-data-url
  [path]
  (let [repo-dir (config/get-repo-dir (state/get-current-repo))]
    (p/let [binary (fs/read-file-raw repo-dir path {})
            blob (js/Blob. (array binary) (clj->js {:type "image"}))]
      (when blob (js/URL.createObjectURL blob)))))

(defn <expand-assets-links-for-db-graph
  "Expand ../assets/ links in custom.css file to blob url.

   Only for db-based graph"
  [css]
  (let [rel-paths (re-seq #"\(['\"]?(\.\./assets/.*?)['\"]?\)" css)
        rel-paths (vec (set (map second rel-paths)))
        fixed-rel-paths (map (fn [p] (path/path-join "./logseq/" p)) rel-paths)]
    (p/let [blob-urls (p/all (map <make-data-url fixed-rel-paths))]
      (reduce (fn [css [rel-path blob-url]]
                (string/replace css rel-path (str "'" blob-url "'")))
              css
              (map vector rel-paths blob-urls)))))

(defn- decode-percent-encoded-file-path
  "Decode one level of %XX escapes in each segment of a path string.

  Markdown file links can keep %20 after the file:// scheme is stripped,
  and a raw URL pathname keeps %20 after unwrap.  Those must become real
  spaces before assets:// encoding, otherwise % is encoded again and the
  URL contains %2520.

  Decoding is per segment so an undecodable filename (e.g. `50%ba.png`,
  where %ba is not valid UTF-8) is kept as literal characters without
  blocking escapes elsewhere in the path."
  [file-path]
  (if (and (string? file-path)
           (re-find #"(?i)%[0-9a-f]{2}" file-path))
    (->> (string/split file-path #"/")
         (map (fn [segment]
                (let [escaped (string/replace segment #"%(?![0-9a-fA-F]{2})" "%25")]
                  (try
                    (.normalize (js/decodeURIComponent escaped) "NFC")
                    ;; Invalid escapes are literal filename characters.
                    (catch :default _ segment)))))
         ;; string/join is deliberate: decoded segments are literal, so
         ;; path-join's '..' / '.' resolution must not run on them.
         #_{:clj-kondo/ignore [:path-invalid-construct/string-join]}
         (string/join "/"))
    file-path))

(defn- file-url->encoded-path
  "Extract the still percent-encoded pathname of a file:// or assets:// URL.

  path/url-to-path is not used here because it decodes the URL before
  reading the pathname: that collapses `%2520` (a literal `%20` in the
  filename) into `%20` (a space).  Decoding the raw pathname once keeps
  the two apart."
  [file-url]
  (if-let [^js url (try
                     (js/URL. (string/replace file-url "assets://" "file://"))
                     (catch :default e
                       (log/error :assets/file-url-parse-failed {:file-url file-url :error e})
                       nil))]
    (let [path (.-pathname url)
          host (.-host url)
          path (if (string/starts-with? path "///")
                 (subs path 2)
                 path)
          ;; assets:// URLs protect a Windows drive colon as
          ;; /logseq__colon/ (see electron.utils/
          ;; decode-protected-assets-schema-path); restore it before the
          ;; drive-letter rule below so it resolves to a native C:/ path
          path (string/replace path "/logseq__colon/" ":/")
          ;; Win path fix: /C: or /C%3A (encoded drive colon) -> C:
          path (if (re-find #"(?i)^/[a-zA-Z](?::|%3A)" path)
                 (subs path 1)
                 path)]
      (if (string/blank? host)
        path
        (str "//" host path)))
    file-url))

(defn- local-file-path->absolute-path
  "Resolve a filesystem path to an absolute native path.

  `~` expands to the user home, `file://`/`assets://` URLs unwrap to their
  raw URL pathname, absolute paths pass through, and `./`/`../`/bare
  relative paths resolve against the graph dir.

  Decoding applies only to the supplied path/URL portion: `%20` (or other
  %XX) left by a stripped file:// link or carried in a URL pathname
  becomes the real character, so later assets:// encoding produces %20
  rather than %2520.  The repo/home prefixes are native paths and are not
  decoded — a literal % in them must stay literal.  See
  decode-percent-encoded-file-path for how literal % is preserved."
  [file-path repo-dir]
  (cond
    (string/starts-with? file-path "~")
    (path/path-join (get-in (state/get-state) [:system/info :home-dir])
                    (decode-percent-encoded-file-path
                     (string/replace-first file-path #"^~[/\\]*" "")))

    (path/is-file-url? file-path)
    (decode-percent-encoded-file-path (file-url->encoded-path file-path))

    (path/absolute? file-path)
    (decode-percent-encoded-file-path (path/file-url-or-path->path file-path))

    :else
    (path/path-join repo-dir (decode-percent-encoded-file-path file-path))))

(defn file-path->assets-url
  "Resolve a local filesystem path to an Electron assets:// URL.

  `~/`, `file://`, absolute paths are used as-is; `./`/`../`/bare relative
  paths resolve against the current graph dir.

  Incoming %20 (or other %XX) in a native path is decoded before the URL is
  encoded, so assets:// contains a single %20 rather than %2520."
  [file-path]
  (path/prepend-protocol "assets:"
                         (protect-windows-drive-in-assets-path
                          (local-file-path->absolute-path file-path
                                                          (config/get-repo-dir (state/get-current-repo))))))

(defn <make-asset-url
  "Make accessible asset url from path.
   If path is absolute url, return it directly.
   If path is relative path, return blob url or file url according to environment."
  ([path] (<make-asset-url path (try (js/URL. path) (catch :default _ nil))))
  ([path ^js js-url]
   ;; path start with "/assets"(editor)
   ;; TODO: Remove compatible for "../assets" related to whiteboards?
   (if config/publishing?
     ;; Relative path needed since assets are not under '/' if published graph is not under '/'
     (string/replace-first path #"^/" "")
     (let [repo (state/get-current-repo)
           repo-dir (config/get-repo-dir repo)
           local-asset? (common-config/local-relative-asset? path)
           ;; Hack for "../assets" path calculation
           rpath (string/replace path #"^(\.\.)?/" "./")
           js-url? (not (nil? js-url))]
       (cond
         js-url?
         path                                               ;; just return the original

         (and (alias-enabled?)
              (check-alias-path? rpath))
         (resolve-asset-real-path-url (state/get-current-repo) rpath)

          (util/electron?)
          (let [full-path (if local-asset?
                            (path/path-join repo-dir rpath)
                            (local-file-path->absolute-path path repo-dir))]
            ;; fullpath will be encoded
            (path/prepend-protocol "assets:" (protect-windows-drive-in-assets-path full-path)))

         :else
         (p/let [binary (fs/read-file-raw repo-dir rpath {})
                 svg? (string/ends-with? rpath ".svg")
                 type (if svg? "image/svg+xml" "image")
                 blob (js/Blob. (array binary) (clj->js {:type type}))]
           (when blob (js/URL.createObjectURL blob))))))))

(defn get-file-checksum
  [^js file]
  (-> (if (string? file) file (.arrayBuffer file))
      (p/then db-asset/<get-file-array-buffer-checksum)))

(defn- field-value
  [payload field-name]
  (or (get payload field-name)
      (get payload (keyword field-name))
      (when (object? payload)
        (aget payload field-name))))

(defn- indexed-object->array
  [payload]
  (let [keys (->> (js/Object.keys payload)
                  (js->clj)
                  (filter #(re-matches #"\d+" %))
                  (sort-by #(js/parseInt % 10)))]
    (when (seq keys)
      (clj->js (map #(aget payload %) keys)))))

(defn- indexed-map->array
  [payload]
  (let [keys (->> (keys payload)
                  (filter #(re-matches #"\d+" (str %)))
                  (sort-by #(js/parseInt (str %) 10)))]
    (when (seq keys)
      (clj->js (map #(get payload %) keys)))))

(defn ->uint8
  [payload]
  (cond
    (and (exists? js/Blob)
         (instance? js/Blob payload))
    payload

    (instance? js/Uint8Array payload)
    payload

    (instance? js/ArrayBuffer payload)
    (js/Uint8Array. payload)

    (and (exists? js/ArrayBuffer)
         (.isView js/ArrayBuffer payload))
    (js/Uint8Array. (.-buffer payload) (.-byteOffset payload) (.-byteLength payload))

    (array? payload)
    (js/Uint8Array. payload)

    (sequential? payload)
    (js/Uint8Array. (clj->js payload))

    (and (= "Buffer" (field-value payload "type"))
         (some? (field-value payload "data")))
    (->uint8 (field-value payload "data"))

    (map? payload)
    (if-let [data (indexed-map->array payload)]
      (js/Uint8Array. data)
      (throw (ex-info "unsupported binary payload"
                      {:payload-type (str (type payload))
                       :keys (mapv str (keys payload))})))

    (and (object? payload)
         (number? (aget payload "length")))
    (js/Uint8Array. payload)

    (object? payload)
    (if-let [data (indexed-object->array payload)]
      (js/Uint8Array. data)
      (throw (ex-info "unsupported binary payload"
                      {:payload-type (str (type payload))
                       :object-tag (try
                                     (.call (.-toString (.-prototype js/Object)) payload)
                                     (catch :default _ nil))
                       :keys (try
                               (js->clj (js/Object.keys payload))
                               (catch :default _ nil))})))

    :else
    (throw (ex-info "unsupported binary payload"
                    {:payload-type (str (type payload))}))))

(defn <get-all-assets
  []
  (if-let [path (config/get-current-repo-assets-root)]
    (p/let [exists? (p/catch (fs/stat path)
                             (constantly nil))]
      (if exists?
        (p/let [result (fs/readdir path {:path-only? true})
                root (common-util/path-normalize (path/url-to-path path))]
          (p/all (map (fn [file-path]
                        (p/let [data (fs/read-file-raw file-path "" {})]
                          [(str "assets" (subs (path/url-to-path file-path) (count root))) data]))
                      result)))
        (p/resolved [])))
    (p/resolved [])))

(defn ensure-assets-dir!
  [repo]
  (p/let [repo-dir (config/get-repo-dir repo)
          assets-dir "assets"
          _ (fs/mkdir-if-not-exists (path/path-join repo-dir assets-dir))]
    [repo-dir assets-dir]))

(defn get-asset-path
  "Get asset path from filename, ensure assets dir exists"
  [filename]
  (p/let [[repo-dir assets-dir] (ensure-assets-dir! (state/get-current-repo))]
    (path/path-join repo-dir assets-dir filename)))

(defn- asset-transfer-in-progress?
  [progress-entry]
  (let [{:keys [loaded total]} progress-entry]
    (and (number? loaded) (number? total) (pos? total) (not= loaded total))))

(defn should-request-remote-asset-download?
  [repo asset-block file-ready? progress]
  (let [asset-uuid (:block/uuid asset-block)
        asset-type (:logseq.property.asset/type asset-block)
        external-url (:logseq.property.asset/external-url asset-block)
        remote-metadata (:logseq.property.asset/remote-metadata asset-block)
        progress-entry (get progress (str asset-uuid))]
    (and (seq repo)
         remote-metadata
         asset-uuid
         (seq asset-type)
         (string/blank? external-url)
         (not file-ready?)
         (not (asset-transfer-in-progress? progress-entry)))))

(defn maybe-request-remote-asset-download!
  [repo asset-block file-ready?]
  (let [progress (get (or (state/get-state :rtc/asset-upload-download-progress) {}) repo)]
    (when (should-request-remote-asset-download? repo asset-block file-ready? progress)
      (state/<invoke-db-worker
       :thread-api/db-sync-request-asset-download
       repo
       (:block/uuid asset-block))
      true)))
