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
  promesa therefore can't be silently shadowed by the 11.0.678 copy."
  (:require [clojure.java.io :as io]
            [clojure.string :as string])
  (:import (java.net URL)
           (java.security MessageDigest)
           (java.util Properties)))

(def patched-version
  "The only funcool/promesa version the patch applies to."
  "11.0.678")

(def patched-file-sha256
  "SHA-256 of promesa/impl/promise.js inside promesa-11.0.678.jar, the file
  the patch was made from and that it replaces on the classpath."
  "e3c46b857c93d1f48d4645911335de626999cced521c05a60eb43e410936f35d")

(defn- class-loader
  ^ClassLoader []
  (or (.getContextClassLoader (Thread/currentThread))
      (ClassLoader/getSystemClassLoader)))

(defn- resolved-version
  "funcool/promesa's version from its jar's pom.properties, or nil when
  promesa isn't on the classpath as a Maven jar."
  []
  (when-let [url (.getResource (class-loader) "META-INF/maven/funcool/promesa/pom.properties")]
    (with-open [in (io/input-stream url)]
      (.getProperty (doto (Properties.) (.load in)) "version"))))

(defn- sha256-hex
  [^URL url]
  (with-open [in (io/input-stream url)]
    (let [digest (MessageDigest/getInstance "SHA-256")
          buf (byte-array 8192)]
      (loop []
        (let [n (.read in buf)]
          (when (pos? n)
            (.update digest buf 0 n)
            (recur))))
      (apply str (map #(format "%02x" (bit-and % 0xff)) (.digest digest))))))

(defn- jar-copies
  "The promesa/impl/promise.js files inside jars on the classpath: the
  upstream file(s) the patched copy in src/promesa-patch shadows."
  []
  (->> (enumeration-seq (.getResources (class-loader) "promesa/impl/promise.js"))
       (filter #(= "jar" (.getProtocol ^URL %)))
       (mapv (fn [^URL url] {:url (str url) :sha256 (sha256-hex url)}))))

(defn check
  "Returns nil when the classpath resolves the promesa the patch was made
  from, else a map describing what it resolves instead."
  []
  (let [version (resolved-version)
        jars (jar-copies)]
    (when-not (and (= patched-version version)
                   (= [patched-file-sha256] (map :sha256 jars)))
      {:expected-version patched-version
       :resolved-version version
       :expected-sha256 patched-file-sha256
       :jar-copies jars})))

(defn- failure-message
  [{version :resolved-version jars :jar-copies}]
  (string/join
   "\n"
   [""
    "*** LOGSEQ PROMESA PATCH: VERSION GUARD FAILED ***"
    (str "src/promesa-patch/promesa/impl/promise.js is a patched copy of funcool/promesa "
         patched-version "'s promise.js (jar sha256 " patched-file-sha256 ").")
    "It replaces the jar's file on the classpath, but this build resolves:"
    (str "  funcool/promesa " (or version "<no Maven jar found>"))
    (str "  jar copies of promesa/impl/promise.js: "
         (if (seq jars) (pr-str jars) "<none>"))
    "Building on would silently replace that promesa's promise.js with the patched 11.0.678 copy."
    "- promesa >= 12.1.0 has the fix (funcool/promesa#173). REMOVE ON UPGRADE: delete src/promesa-patch/,"
    "  its :paths entries in deps.edn, deps/db-sync/deps.edn and deps/publish/deps.edn, and its tests"
    "  (src/test/logseq/promesa_patch_test.cljs, src/test/logseq/promesa_patch_guard_test.cljs,"
    "  src/test/frontend/db/transact_promesa_drain_test.cljs)."
    "- Otherwise re-check the patch against the new promise.js, then update patched-version and"
    "  patched-file-sha256 in src/promesa-patch/logseq/promesa_patch.clj."
    ""]))

(defmacro assert-patched-promesa!
  "Fails the build unless the classpath resolves exactly the promesa the
  patch was made from. Expands to the resolved promesa version."
  []
  (when-let [problem (check)]
    (throw (ex-info (failure-message problem) problem)))
  patched-version)
