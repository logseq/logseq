/**
 * @license LOGSEQ-PROMESA-DRAIN-PATCH funcool/promesa 11.0.678 promesa/impl/promise.js
 * patched by Logseq: processNextTick task-local outcome (funcool/promesa#173).
 * REMOVE ON UPGRADE. See the header comment below.
 */

// ===========================================================================
// LOGSEQ LOCAL PATCH of funcool/promesa 11.0.678 -- REMOVE ON UPGRADE
// ===========================================================================
//
// What this file is: promesa 11.0.678's `promesa/impl/promise.js`, copied
// from the Clojars jar (sha256 e3c46b857c93d1f4...), with ONE change in
// `processNextTick`'s drain loop, marked "LOGSEQ PATCH" below. Apart from
// that, the file differs from the jar's copy only by this header and the
// `goog.require` of the version guard. `src/promesa-patch` is listed first in
// the `:paths` of deps.edn, deps/db-sync/deps.edn and deps/publish/deps.edn,
// and project paths come before every jar on the classpath, so this copy
// replaces the jar's file in every shadow-cljs build: app, db-worker,
// db-worker-node, electron, mobile, publishing, the unit tests, db-sync and
// publish workers.
//
// Known exception, nbb-logseq: @logseq/nbb-logseq bundles its own
// precompiled promesa 11.x (lib/nbb_promesa.js) and never reads this file,
// so the deps/* nbb tests (and scripts/ run with nbb-logseq) still have the
// drain leak. If a deps/* nbb test ever flakes with a rejection that belongs
// to another chain, suspect this first. It goes away with the promesa 12.3.x
// upgrade (nbb-logseq rebuilt against it).
//
// Why: in 11.0.678, `processNextTick` declares `rvalue` and `rcause` once per
// drain of a promise's callback queue and never resets them. Once one queued
// callback throws, every later callback drained from that promise in the same
// run is rejected with the FIRST callback's error, although its own code ran
// fine. `p/do!`, `p/let` and `(p/resolved nil)` all start from one shared
// resolved-nil promise (NULL_PROMISE), so unrelated chains started in the
// same turn share a drain: a synchronous throw in one chain's first step
// rejects the others. In Logseq that can drop an outliner write before it
// reaches the db worker, leaving its promise pending and the editor stuck
// (diagnosis #26).
//
// The fix makes each task's outcome local to that task, as upstream did.
// NULL_PROMISE stays shared: with task-local outcomes, sharing it is
// harmless (upstream kept it too). Nothing else is changed: not p/catch,
// falsy rejections, p/finally, p/all or callback timing.
//
// Upstream: funcool/promesa PR #173 (issues #172 and #176), "Make promise
// task outcome task-local in processNextTick". Fixed in promesa 12.1.0. No
// 11.x release has the fix; 12.x also changes other semantics, so the
// upgrade is its own task.
//
// REMOVE ON UPGRADE: when funcool/promesa is bumped (deps.edn and the
// deps/common, deps/graph-parser, deps/shui and deps/publish pins), delete
// src/promesa-patch/, its :paths entries in deps.edn, deps/db-sync/deps.edn
// and deps/publish/deps.edn, and its tests
// src/test/logseq/promesa_patch_test.cljs,
// src/test/logseq/promesa_patch_guard_test.cljs and
// src/test/frontend/db/transact_promesa_drain_test.cljs.
//
// Version guard: src/promesa-patch/logseq/promesa_patch.clj, through the
// `goog.require("logseq.promesa_patch")` below. Every build that compiles
// this file also compiles that namespace, which fails the build unless the
// resolved funcool/promesa is exactly 11.0.678 and the jar's own
// promesa/impl/promise.js is the file this patch was made from. It finds
// both through the build's classloader (pom.properties and promise.js as
// classpath resources), never through a ~/.m2 path or a jar file name, so a
// fresh or relocated Maven cache doesn't matter. Test:
// src/test/logseq/promesa_patch_guard_test.cljs.
// ===========================================================================

"use strict";

goog.provide("promesa.impl.promise");
goog.provide("promesa.impl.promise.PromiseImpl");
goog.provide("promesa.impl.promise.CancellationError");

// LOGSEQ PATCH: version guard, see the header.
goog.require("logseq.promesa_patch");

goog.scope(function() {
  const self = promesa.impl.promise;
  const root = goog.global;

  const PENDING = Symbol("state/pending");
  const RESOLVED = Symbol("state/resolved");
  const REJECTED = Symbol("state/rejected");

  const QUEUE = Symbol("queue");
  const STATE = Symbol("state");
  const VALUE = Symbol("value");

  const RESOLVE_TYPE_FLATTEN = Symbol("resolve-type/flatten");
  const RESOLVE_TYPE_BIND = Symbol("resolve-type/bind");
  const RESOLVE_TYPE_MAP = Symbol("resolve-type/map");

  const defaultResolveMapHandler = (v) => v;
  const defaultResolveBindHandler = (v) => self.resolved(v);
  const defaultRejectHandler = (c) => {throw c;};

  class CancellationError extends Error {}

  class PromiseImpl {
    constructor (val) {
      this[QUEUE] = [];
      this[STATE] = PENDING;
      this[VALUE] = undefined;

      if (val !== undefined) {
        transition(this, RESOLVED, val);
      }
    }

    get state () {
      return this[STATE];
    }

    get value () {
      return this[VALUE];
    }

    then (resolve, reject) {
      const deferred = new PromiseImpl();

      this[QUEUE].push({
        type: RESOLVE_TYPE_FLATTEN,
        resolve: resolve ?? defaultResolveMapHandler,
        reject: reject ?? defaultRejectHandler,
        complete: completeDeferredFn(deferred)
      });

      // console.log("then",
      //             "uid:", goog.getUid(this),
      //             "return-uid:", goog.getUid(deferred),
      //             "state:", this[STATE],
      //             "value:", fmtValue(this[VALUE]));

      process(this);
      return deferred;
    }

    catch (reject) {
      return this.then(null, reject);
    }

    finally (f) {
      this[QUEUE].push({
        type: RESOLVE_TYPE_FLATTEN,
        resolve: (value) => f(),
        reject: (cause) => f(),
        complete: (value, cause) => null
      });

      return this;
    }

    fmap (resolve, reject) {
      const deferred = new PromiseImpl();

      this[QUEUE].push({
        type: RESOLVE_TYPE_MAP,
        resolve: resolve ?? defaultResolveMapHandler,
        reject: reject ?? defaultRejectHandler,
        complete: completeDeferredFn(deferred)
      });

      // console.log("fmap",
      //             "uid:", goog.getUid(this),
      //             "return-uid:", goog.getUid(deferred),
      //             "state:", this[STATE],
      //             "value:", fmtValue(this[VALUE]));

      process(this);
      return deferred;
    }

    fbind (resolve, reject) {
      const deferred = new PromiseImpl();

      this[QUEUE].push({
        type: RESOLVE_TYPE_BIND,
        resolve: resolve ?? defaultResolveBindHandler,
        reject: reject ?? defaultRejectHandler,
        complete: completeDeferredFn(deferred)
      });

      // console.log("fbind",
      //             "uid:", goog.getUid(this),
      //             "return-uid:", goog.getUid(deferred),
      //             "state:", this[STATE],
      //             "value:", fmtValue(this[VALUE]));

      process(this);
      return deferred;
    }

    handle (fn, resolveType) {
      resolveType = resolveType ?? RESOLVE_TYPE_MAP;

      this[QUEUE].push({
        type: resolveType,
        resolve: defaultResolveMapHandler,
        reject: defaultRejectHandler,
        complete: fn
      });

      process(this);
    }

    // Deferred Methods

    resolve(value) {
      if (this[STATE] === PENDING) {
        // console.log(":: [deferred:resolve]",
        //             "uid:", goog.getUid(this),
        //             "value:", fmtValue(value));

        transition(this, RESOLVED, value);
      }
      return null;
    }

    reject(cause) {
      if (this[STATE] === PENDING) {
        // console.log(":: [deferred:reject]",
        //             "uid:", goog.getUid(this),
        //             "value:", fmtValue(cause));
        transition(this, REJECTED, cause);
      }
      return null;
    }

    isPending() {
      const state = this[STATE];
      return state === PENDING;
    }

    isResolved() {
      const state = this[STATE];
      return state === RESOLVED;
    }

    isRejected() {
      const state = this[STATE];
      return state === REJECTED;
    }

    isCancelled() {
      const state = this[STATE];
      const value = this[VALUE];
      return (state === REJECTED && isCancellationError(value));
    }

    cancel() {
      this.reject(new CancellationError("promise cancelled"));
    }
  }

  const nextTick = (() => {
    if (typeof root.Promise === "function") {
      const resolved = Promise.resolve(null);
      return function queueMicrotaskWithPromise(f, p) {
        resolved.then(() => f(p));
      };
    } else if (typeof root.setImmediate === "function") {
      return root.setImmediate;
    } else if (typeof root.setTimeout === "function") {
      return (f, p) => root.setTimeout(f, 0, p);
    } else {
      // console.error("No nextTick. How we gonna do this?");
      return (f, p) => f.call(this, p);
    }
  })();

  function isCancellationError(v) {
    return v instanceof CancellationError;
  }

  function fmtValue (o) {
    if (isThenable(o)) {
      return `<PROMISE:${goog.getUid(o)}>`;
    } else if (o instanceof Error) {
      return `<EXCEPTION:'${o.message}'>`;
    } else if (o === null || o === undefined) {
      return `${o}`;
    } else if (typeof o === "function") {
      return `<FN:${goog.getUid(o)}>`;
    } else {
      return `${o.toString()}`;
    }
  }

  function isSome(o) {
    return o !== null && o !== undefined;
  }

  function isFunction (o) {
    return typeof o === "function";
  }

  function isThenable (o) {
    if (goog.isObject(o)) {
      const thenFn = o.then;
      return isFunction(thenFn);
    } else {
      return false;
    }
  }

  function constantly(v) {
    return () => v;
  }

  function identity (v) {
    return v;
  }

  function isPromiseImpl (v) {
    return v instanceof PromiseImpl;
  }

  function completeDeferredFn(deferred) {
    return (value, cause) => {
      if (cause) {
        deferred.reject(cause);
      } else {
        deferred.resolve(value);
      }
    };
  }

  function process(p) {
    if (p[STATE] === PENDING) return;
    nextTick(processNextTick, p);
    return p;
  }

  function processNextTick(p) {
    if (p[QUEUE].length === 0) return;

    const state = p[STATE];
    const value = p[VALUE];

    // console.log(":: process:",
    //             "uid:", goog.getUid(p),
    //             "queue size:", p[QUEUE].length,
    //             "state:", p[STATE],
    //             "value:", fmtValue(p[VALUE]));

    while (p[QUEUE].length) {
      // LOGSEQ PATCH (funcool/promesa#173, see the header): the outcome
      // (rvalue/rcause) is local to each task. 11.0.678 declared
      // `let task, rvalue, rcause;` once, above this loop, so the error of
      // one throwing task was kept for every later task of this drain and
      // rejected them with it.
      const task = p[QUEUE].shift();
      let rvalue, rcause;

      // console.log(":: process-task:",
      //             "deferred-uid:", task.deferred ? goog.getUid(task.deferred) : null,
      //             "type:", task.type);

      try {
        if (state === RESOLVED) {
          rvalue = task.resolve(value)
        } else if (state === REJECTED) {
          rvalue = task.reject(value)
        } else {
          rcause = new TypeError("invalid state");
        }
      } catch (e) {
        rcause = e;
      }

      resolveTask(task, rvalue, rcause);
    }
  }

  function resolveTask(task, value, cause) {

    if (task.complete === undefined) return;

    if (cause) {
      task.complete(null, cause);
    } else {
      if (task.type === RESOLVE_TYPE_MAP) {
        // console.trace(task);
        task.complete(value, null);
      } else if (task.type === RESOLVE_TYPE_FLATTEN) {
        if (isPromiseImpl(value)) {
          value.handle((v, c) => {
            resolveTask(task, v, c);
          });
        } else if (isThenable(value)) {
          value.then((v) => {
            resolveTask(task, v, null);
          }, (c) => {
            resolveTask(task, null, c);
          });
        } else {
          task.complete(value, null);
        }
      } else if (task.type === RESOLVE_TYPE_BIND) {
        if (isPromiseImpl(value)) {
          value.handle((v, c) => {
            task.complete(v, c);
          });
        } else if (isThenable(value)) {
          value.then((v) => {
            task.complete(v, null);
          }, (c) => {
            task.complete(null, c);
          });
        } else {
          task.complete(null, new TypeError("expected thenable"));
        }
      } else {
        task.complete(null, new TypeError("internal: invalid resolve type"));
      }
    }
  }

  function transition(p, state, value) {
    // console.log(">> transition",
    //             "uid:", goog.getUid(p),
    //             "from-state:", p[STATE],
    //             "to-state:", state,
    //             "value:", fmtValue(value),
    //             "queue:", p[QUEUE].length);

    if (p[STATE] === state ||
        p[STATE] !== PENDING) {
      return;
    }

    p[STATE] = state;
    p[VALUE] = value;

    return processNextTick(p);
  }

  self.PromiseImpl = PromiseImpl;
  self.CancellationError = CancellationError;
  self.isCancellationError = isCancellationError;

  self.deferred = () => {
    return new PromiseImpl();
  };

  const NULL_PROMISE = new PromiseImpl(null);

  self.resolved = function resolved (value) {
    if (value === null) {
      return NULL_PROMISE;
    } else {
      const p = new PromiseImpl();
      p[STATE] = RESOLVED;
      p[VALUE] = value;
      // console.log("++ [resolved]", "uid:", goog.getUid(p), "value:", value);

      return p;
    }
  };

  self.rejected = function rejected (reason) {
    const p = new PromiseImpl();
    p[STATE] = REJECTED;
    p[VALUE] = reason;

    // console.log("++ [rejected]", "uid:", goog.getUid(p), "value:", fmtValue(reason));

    return p;
  };

  self.all = function all (promises) {
    return promises.reduce((acc, p) => {
      return acc.then((results) => {
        return self.coerce(p).fmap((v) => {
          results.push(v);
          return results;
        });
      });
    }, self.resolved([]));
  };

  self.coerce = function coerce (promise) {
    if (promise instanceof PromiseImpl) {
      return promise;
    } else if (isThenable(promise)) {
      const deferred = self.deferred();
      promise.then((v) => {
        deferred.resolve(v);
      }, (c) => {
        deferred.reject(c);
      });
      return deferred;
    } else if (promise instanceof Error) {
      return self.rejected(promise);
    } else {
      return self.resolved(promise);
    }
  };

  self.race = function race (promises) {
    const deferred = self.deferred();

    promises.forEach((p) => {
      self.coerce(p).handle((v, c) => {
        if (c) {
          deferred.reject(c);
        } else {
          deferred.resolve(v);
        }
      });
    });

    return deferred;
  };

  self.nextTick = nextTick;

  self.PENDING = PENDING;
  self.RESOLVED = RESOLVED;
  self.REJECTED = REJECTED;
});
