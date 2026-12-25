(ns frontend.bench-util
  "Timing helpers for the speed benchmarks (`*-bench` namespaces, the
  :benchmark build, run by `bb dev:benchmark`). The unit tests prove the work
  shape; these keep the old wall-clock limits, measured on demand."
  (:require [cljs.test :refer [is]]))

(defn now-ms
  "A monotonic clock (ms)."
  []
  (.now js/performance))

(defn time-ms
  "Calls `f` once. Returns `{:elapsed ms :result value}`."
  [f]
  (let [start (now-ms)
        result (f)]
    {:elapsed (- (now-ms) start)
     :result result}))

(defn fastest
  "The fastest of `attempts` calls of `f`, as `time-ms` gives it."
  [attempts f]
  (->> (repeatedly attempts #(time-ms f))
       (apply min-key :elapsed)))

(defn- cpu-time-us
  "The CPU time (µs) used so far: this thread's, where Node has a clock for
   it (23.9 on), so V8's helper threads (concurrent GC over a big heap) don't
   count; else the process's. Its resolution can be as coarse as 1 ms."
  []
  (let [^js used (if (.-threadCpuUsage js/process)
                   (js/process.threadCpuUsage)
                   (js/process.cpuUsage))]
    (+ (.-user used) (.-system used))))

(defn median-cpu-ms
  "The median CPU time (ms) spent in `n` calls of `f`, after `warm-up`
   calls."
  [f & {:keys [warm-up n] :or {warm-up 3 n 11}}]
  (dotimes [_ warm-up] (f))
  (let [cpu-ms (fn []
                 (let [start (cpu-time-us)]
                   (f)
                   (/ (- (cpu-time-us) start) 1000)))
        times (sort (repeatedly n cpu-ms))]
    (nth times (quot n 2))))

(defn report!
  "Prints one benchmark's measurement, then asserts it is below `limit`."
  [label measured limit unit]
  (println (str "BENCHMARK " label ": " (.toFixed measured 2) " " unit
                " (limit " limit " " unit ")"))
  (is (< measured limit)
      (str label " took " measured " " unit ", limit " limit " " unit)))
