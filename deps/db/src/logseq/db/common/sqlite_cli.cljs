(ns ^:node-only logseq.db.common.sqlite-cli
  "Primary ns to interact with DB files with node.js based CLIs"
  (:require ["better-sqlite3" :as sqlite3]
            ["path" :as node-path]
            ["node:zlib" :as zlib]
            [cljs-bean.core :as bean]
            [clojure.string :as string]
            [datascript.storage :refer [IStorage]]
            [logseq.common.graph :as common-graph]
            [logseq.db.common.sqlite :as common-sqlite]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.util :as sqlite-util]))

;; Reference same sqlite default class in cljs + nbb without needing .cljc
(def sqlite (if (find-ns 'nbb.core) (aget sqlite3 "default") sqlite3))

(defn query
  "Run a sql query against the given better-sqlite3 db"
  [^js db sql]
  (let [stmt (.prepare db sql)]
    (.all ^object stmt)))

(defn- upsert-addr-content!
  "Upsert addr+data-seq. Should be functionally equivalent to db-worker/upsert-addr-content!"
  [^js db data]
  (assert db ::upsert-addr-content!)
  (let [insert (.prepare db "INSERT INTO kvs (addr, content, addresses) values ($addr, $content, $addresses) on conflict(addr) do update set content = $content, addresses = $addresses where kvs.content is not excluded.content or kvs.addresses is not excluded.addresses")
        insert-many (.transaction ^object db
                                  (fn [data]
                                    (doseq [item data]
                                      (.run ^object insert item))))]
    (insert-many data)))

(defn- restore-data-from-addr
  "Should be functionally equivalent to db-worker/restore-data-from-addr"
  [db addr]
  (when-let [result (-> (query db (str "select content, addresses from kvs where addr = " addr))
                        first)]
    (let [addresses (some-> (.-addresses ^js result) js/JSON.parse)
          data (sqlite-util/read-node-content (.-content ^js result))]
      (if (and addresses (map? data))
        (assoc data :addresses addresses)
        data))))

(def store-profile-state
  "Optional map. When set, each sqlite -store records {:ms :n :nodes :series}."
  (atom nil))

(defn- pack-content [data]
  (let [text (sqlite-util/write-transit-str data)
        size (js/Buffer.byteLength text)]
    (if (<= 128 size 16777216)
      (let [level (.-ZSTD_c_compressionLevel zlib/constants)
            frame (zlib/zstdCompressSync text #js {:params (js-obj level 3)})]
        (if (< (.-length frame) size) frame text))
      text)))

(defn- store-addr-content!
  [db addr+data-seq]
  (let [data (map
              (fn [[addr data]]
                (let [data' (if (map? data) (dissoc data :addresses) data)
                      addresses (when (map? data)
                                  (when-let [addresses (:addresses data)]
                                    (js/JSON.stringify (bean/->js addresses))))]
                  #js {:addr addr
                       :content (pack-content data')
                       :addresses addresses}))
              addr+data-seq)]
    (upsert-addr-content! db data)))

(defn new-sqlite-storage
  "Creates a datascript storage for sqlite. Should be functionally equivalent to db-worker/new-sqlite-storage"
  [db]
  (reify IStorage
    (-store [_ addr+data-seq _delete-addrs]
      ;; Only difference from db-worker impl is that js data maps don't start with '$' e.g. :$addr -> :addr
      (if @store-profile-state
        (let [start (js/Date.now)
              n (count addr+data-seq)]
          (store-addr-content! db addr+data-seq)
          (let [ms (- (js/Date.now) start)]
            (swap! store-profile-state
                   (fn [s]
                     (-> s
                         (update :ms (fnil + 0) ms)
                         (update :n (fnil inc 0))
                         (update :nodes (fnil + 0) n)
                         (update :series (fnil conj []) ms))))))
        (store-addr-content! db addr+data-seq)))
    (-restore [_ addr]
      (restore-data-from-addr db addr))))

(defn open-sqlite-datascript!
  "Returns a map including `conn` for datascript connection and `sqlite` for sqlite connection"
  ([db-full-path]
   (open-sqlite-datascript! nil db-full-path))
  ([graphs-dir db-name]
   (let [db-full-path
         (if (nil? graphs-dir)
           db-name
           (second (common-sqlite/get-db-full-path graphs-dir db-name)))
         db (new sqlite db-full-path nil)]
     (common-sqlite/create-kvs-table! db)
     (let [storage (new-sqlite-storage db)
           conn (common-sqlite/get-storage-conn storage db-schema/schema)]
       {:sqlite db
        :conn conn}))))

(defn open-db!
  "For a given database name, opens a sqlite db connection for it, creates
  needed sqlite tables if not created and returns a datascript connection that's
  connected to the sqlite db"
  ([db-full-path]
   (open-db! nil db-full-path))
  ([graphs-dir db-name]
   (:conn (open-sqlite-datascript! graphs-dir db-name))))

(defn ->open-db-args
  "Creates args for open-db from a graph arg. Works for relative and absolute paths and
   defaults to ~/logseq/graphs/ when no '/' present in name"
  [graph-dir-or-path]
  ;; Pass full path directly to allow for paths that don't have standard graph naming convention
  (if (node-path/isAbsolute graph-dir-or-path)
    [graph-dir-or-path]
    (if (string/includes? graph-dir-or-path "/")
      (let [resolve-path' #(if (node-path/isAbsolute %) %
                             ;; $ORIGINAL_PWD used by bb tasks to correct current dir
                               (node-path/join (or js/process.env.ORIGINAL_PWD ".") %))]
        ((juxt node-path/dirname node-path/basename) (resolve-path' graph-dir-or-path)))
      [(common-graph/expand-home (common-graph/get-default-graphs-dir)) graph-dir-or-path])))
