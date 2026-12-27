(ns logseq.promesa-patch
  "Version guard for Logseq's local patch of funcool/promesa 11.0.678,
  src/promesa-patch/promesa/impl/promise.js (see that file's header).
  REMOVE ON UPGRADE, together with the patched file.

  The patched file requires the cljs side of this namespace, so every build
  that compiles the patch expands `assert-patched-promesa!`. The macro runs
  in the build's JVM, on the build's classpath, and throws (failing the
  build) unless the classpath resolves exactly the promesa the patch was made
  from: funcool/promesa `patched-version`, whose own
  promesa/impl/promise.js has the SHA-256 `patched-file-sha256`. A bumped
  promesa therefore can't be silently shadowed by the 11.0.678 copy.

  Everything is looked up as classpath resources through the build's
  classloader, never through a filesystem path: no ~/.m2 location, jar file
  name or resolver is assumed, so a fresh, restored or relocated Maven cache
  sees the same result. Every copy of each resource is checked, not just the
  first, and the patched copy is told apart from upstream copies by its
  content (`patch-marker`), not by where it lives."
  (:require [clojure.java.io :as io]
            [clojure.string :as string])
  (:import (java.io ByteArrayOutputStream)
           (java.net URL)
           (java.nio.charset StandardCharsets)
           (java.security MessageDigest)
           (java.util Properties)))

(def patched-version
  "The only funcool/promesa version the patch applies to."
  "11.0.678")

(def patched-file-sha256
  "SHA-256 of promesa/impl/promise.js inside promesa-11.0.678.jar, the file
  the patch was made from and that it replaces on the classpath."
  "e3c46b857c93d1f48d4645911335de626999cced521c05a60eb43e410936f35d")

(def ^:private patch-marker
  "In the patched promise.js's license header; upstream copies lack it."
  "LOGSEQ-PROMESA-DRAIN-PATCH")

(def ^:private pom-properties
  "META-INF/maven/funcool/promesa/pom.properties")

(def ^:private promise-js
  "promesa/impl/promise.js")

(defn- class-loader
  ^ClassLoader []
  (or (.getContextClassLoader (Thread/currentThread))
      (ClassLoader/getSystemClassLoader)))

(defn- classpath-copies
  "Every copy of the resource `path` on the classpath, in classpath order,
  each URL once."
  [path]
  (reduce (fn [urls ^URL url]
            (if (some #(= (str url) (str %)) urls) urls (conj urls url)))
          []
          (enumeration-seq (.getResources (class-loader) path))))

(defn- read-bytes
  ^bytes [^URL url]
  (with-open [in (io/input-stream url)
              out (ByteArrayOutputStream.)]
    (io/copy in out)
    (.toByteArray out)))

(defn- sha256-hex
  [^bytes data]
  (let [digest (.digest (MessageDigest/getInstance "SHA-256") data)]
    (apply str (map #(format "%02x" (bit-and % 0xff)) digest))))

(defn- pom-version
  [^URL url]
  (with-open [in (io/input-stream url)]
    (.getProperty (doto (Properties.) (.load in)) "version")))

(defn inspect
  "What the classpath resolves: every funcool/promesa pom.properties with its
  version, and every promesa/impl/promise.js with its SHA-256 and whether it
  is the patched copy."
  []
  {:pom-properties (mapv (fn [url] {:url (str url) :version (pom-version url)})
                         (classpath-copies pom-properties))
   :promise-js (mapv (fn [url]
                       (let [data (read-bytes url)]
                         {:url (str url)
                          :sha256 (sha256-hex data)
                          :patched? (string/includes? (String. ^bytes data StandardCharsets/UTF_8)
                                                      patch-marker)}))
                     (classpath-copies promise-js))})

(defn check
  "Returns nil when the classpath resolves the promesa the patch was made
  from: at least one funcool/promesa pom.properties, all of version
  `patched-version`, and at least one upstream promise.js, all with SHA-256
  `patched-file-sha256`. Otherwise returns what `inspect` found."
  []
  (let [{poms :pom-properties copies :promise-js :as found} (inspect)
        upstream (remove :patched? copies)]
    (when-not (and (seq poms)
                   (every? #(= patched-version (:version %)) poms)
                   (seq upstream)
                   (every? #(= patched-file-sha256 (:sha256 %)) upstream))
      (assoc found
             :expected-version patched-version
             :expected-sha256 patched-file-sha256))))

(defn- failure-message
  [{poms :pom-properties copies :promise-js}]
  (let [upstream (remove :patched? copies)]
    (string/join
     "\n"
     [""
      "*** LOGSEQ PROMESA PATCH: VERSION GUARD FAILED ***"
      (str "src/promesa-patch/promesa/impl/promise.js is a patched copy of funcool/promesa "
           patched-version "'s promise.js (sha256 " patched-file-sha256 ").")
      "It replaces promesa's own file on the classpath, but this build resolves:"
      (str "  funcool/promesa version(s): "
           (if (seq poms)
             (string/join ", " (map #(str (:version %) " (" (:url %) ")") poms))
             "<none: no META-INF/maven/funcool/promesa/pom.properties on the classpath>"))
      (str "  upstream promesa/impl/promise.js: "
           (if (seq upstream)
             (string/join ", " (map #(str "sha256 " (:sha256 %) " (" (:url %) ")") upstream))
             "<none>"))
      "Building on would silently replace that promesa's promise.js with the patched 11.0.678 copy."
      "- promesa >= 12.1.0 has the fix (funcool/promesa#173). REMOVE ON UPGRADE: delete src/promesa-patch/,"
      "  its :paths entries in deps.edn, deps/db-sync/deps.edn and deps/publish/deps.edn, and its tests"
      "  (src/test/logseq/promesa_patch_test.cljs, src/test/logseq/promesa_patch_guard_test.cljs,"
      "  src/test/frontend/db/transact_promesa_drain_test.cljs)."
      "- Otherwise re-check the patch against the new promise.js, then update patched-version and"
      "  patched-file-sha256 in src/promesa-patch/logseq/promesa_patch.clj."
      ""])))

(defmacro assert-patched-promesa!
  "Fails the build unless the classpath resolves exactly the promesa the
  patch was made from. Expands to the resolved promesa version."
  []
  (when-let [problem (check)]
    (throw (ex-info (failure-message problem) problem)))
  patched-version)
