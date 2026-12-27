(in-package #:mcp-backend-stdio/tests)

;;; 0.4.0 (#10): BACKEND-MCP-SERVE dispatches :CONCURRENT with initialize as
;;; a barrier. Clients here pipeline everything and close their end, as a
;;; scripted client does. Waits have deadlines: a serial server fails a test
;;; instead of hanging the suite.

(defun %request (id method params)
  (rpc-protocol:encode-request method params :id id))

(defun %initialize (id)
  (%request id "initialize"
            (mcp-protocol:json-object "protocolVersion" "2025-11-25"
                                      "capabilities" (mcp-protocol:json-object)
                                      "clientInfo" (mcp-protocol:json-object "name" "t" "version" "0"))))

(defun %initialized ()
  (rpc-protocol:encode-notification "notifications/initialized" (mcp-protocol:json-object)))

(defun %call (id name &optional progress-token)
  (%request id "tools/call"
            (if progress-token
                (mcp-protocol:json-object "name" name "arguments" (mcp-protocol:json-object)
                                          "_meta" (mcp-protocol:json-object "progressToken" progress-token))
                (mcp-protocol:json-object "name" name "arguments" (mcp-protocol:json-object)))))

(defun %serve-lines (server lines &rest args)
  "Serve LINES to SERVER over string streams (ARGS go to BACKEND-MCP-SERVE).
→ the decoded output messages, in the order written."
  (let ((in (make-string-input-stream (format nil "~{~A~%~}" lines)))
        (out (make-string-output-stream)))
    (apply #'mcp-protocol:backend-mcp-serve (mcp-backend-stdio:make-stdio-mcp-backend) server
           :input in :output out args)
    (with-input-from-string (s (get-output-stream-string out))
      (loop for line = (read-line s nil) while line
            collect (rpc-protocol:decode-message line)))))

(defun %tool (server name handler)
  (mcp-protocol:register-tool
   server (mcp-protocol:make-mcp-tool name :input-schema (mcp-protocol:json-object "type" "object")
                                           :handler handler)))

(defun %make-server (name)
  (make-instance 'mcp-protocol:mcp-server :name name :version "0.1.0"))

(defun %ids (messages)
  (remove nil (mapcar (lambda (m) (gethash "id" m)) messages)))

(defun %by-id (messages id)
  (find id messages :key (lambda (m) (gethash "id" m))))

(defun %text (message)
  (gethash "text" (elt (gethash "content" (gethash "result" message)) 0)))

(defun %wait-for (predicate &optional (seconds 5))
  "Poll PREDICATE until true (→ its value) or SECONDS pass (→ NIL)."
  (loop repeat (* seconds 100)
          thereis (funcall predicate)
        do (sleep 0.01)))

(deftest serve-slow-call-does-not-hold-a-fast-one
  (let ((server (%make-server "slow-fast"))
        (fast-ran nil))
    (%tool server "slow" (lambda (args)
                           (declare (ignore args))
                           ;; a serial server never runs "fast" while this waits
                           (if (%wait-for (lambda () fast-ran)) "released" "timed out")))
    (%tool server "fast" (lambda (args)
                           (declare (ignore args))
                           (setf fast-ran t)
                           "fast"))
    (let ((msgs (%serve-lines server (list (%initialize 1) (%initialized)
                                           (%call 2 "slow") (%call 3 "fast")))))
      (ok (and (eql 1 (first (%ids msgs))) (equal '(1 2 3) (sort (%ids msgs) #'<)))
          "initialize first; the slow call may end before the fast answer is written")
      (ok (equal "fast" (%text (%by-id msgs 3))))
      (ok (equal "released" (%text (%by-id msgs 2))) "the slow call saw the fast one run"))))

(deftest serve-reader-dispatch-is-one-at-a-time
  (let ((server (%make-server "reader"))
        (fast-ran nil))
    (%tool server "slow" (lambda (args)
                           (declare (ignore args))
                           (if (%wait-for (lambda () fast-ran) 0.3) "released" "timed out")))
    (%tool server "fast" (lambda (args) (declare (ignore args)) (setf fast-ran t) "fast"))
    (let ((msgs (%serve-lines server (list (%initialize 1) (%call 2 "slow") (%call 3 "fast"))
                              :dispatch :reader)))
      (ok (equal '(1 2 3) (%ids msgs)) ":dispatch :reader keeps the 0.3 loop")
      (ok (equal "timed out" (%text (%by-id msgs 2)))))))

(defclass cancel-server (mcp-protocol:mcp-server)
  ((cancelled :initform nil :accessor cancelled)))

(defmethod mcp-protocol:mcp-cancel ((server cancel-server) &key request-id reason)
  (declare (ignore reason))
  (push request-id (cancelled server))
  t)

(deftest serve-cancel-arrives-while-the-call-runs
  (let ((server (make-instance 'cancel-server :name "cancel" :version "0.1.0")))
    (%tool server "slow" (lambda (args)
                           (declare (ignore args))
                           (if (%wait-for (lambda () (member 2 (cancelled server))))
                               "cancelled" "timed out")))
    (let ((msgs (%serve-lines server
                              (list (%initialize 1) (%initialized) (%call 2 "slow")
                                    (rpc-protocol:encode-notification
                                     "notifications/cancelled"
                                     (mcp-protocol:json-object "requestId" 2 "reason" "user"))))))
      (ok (equal "cancelled" (%text (%by-id msgs 2)))
          "MCP-CANCEL ran while tools/call was running"))))

(deftest serve-cancel-reaches-the-running-tool
  ;; 0.6.0 (mcp-protocol#25): no server class needed; the pipelined cancel counts too
  (dolist (id '(2 "two"))
    (let ((server (%make-server "cancel-token")))
      (%tool server "slow" (lambda (args)
                             (declare (ignore args))
                             (if (%wait-for #'mcp-protocol:mcp-request-cancelled-p) "cancelled" "timed out")))
      (%tool server "other" (lambda (args)
                              (declare (ignore args))
                              (if (%wait-for #'mcp-protocol:mcp-request-cancelled-p 0.5) "cancelled" "done")))
      (let ((msgs (%serve-lines server
                                (list (%initialize 1) (%initialized) (%call id "slow") (%call 3 "other")
                                      (rpc-protocol:encode-notification
                                       "notifications/cancelled"
                                       (mcp-protocol:json-object "requestId" id "reason" "user"))))))
        (ok (equal "cancelled" (%text (find id msgs :key (lambda (m) (gethash "id" m)) :test #'equal)))
            (format nil "id ~S" id))
        (ok (equal "done" (%text (%by-id msgs 3))) "the other call runs on")))))

(defclass slow-initialize-server (mcp-protocol:mcp-server)
  ((initialized-p :initform nil :accessor initialized-p)))

(defmethod mcp-protocol:mcp-initialize :after ((server slow-initialize-server) &key &allow-other-keys)
  (sleep 0.2)
  (setf (initialized-p server) t))

(deftest serve-initialize-is-a-barrier
  (let ((server (make-instance 'slow-initialize-server :name "barrier" :version "0.1.0")))
    (%tool server "probe" (lambda (args)
                            (declare (ignore args))
                            (if (initialized-p server) "after" "before")))
    (let ((msgs (%serve-lines server (list (%initialize 1) (%initialized) (%call 2 "probe")))))
      (ok (equal '(1 2) (%ids msgs)))
      (ok (equal "after" (%text (%by-id msgs 2)))
          "a call pipelined after initialize waits for its answer"))))

(deftest serve-progress-from-handler-threads-stays-whole
  (let ((server (%make-server "progress"))
        (names '("a" "b" "c" "d")))
    (dolist (name names)
      (%tool server name (lambda (args)
                           (declare (ignore args))
                           (dotimes (i 50) (mcp-protocol:send-progress server i :total 50))
                           "done")))
    (let* ((msgs (%serve-lines server
                               (cons (%initialize 1)
                                     (loop for name in names for id from 2
                                           collect (%call id name id)))))
           (tokens (mapcar (lambda (m)
                             (let ((p (gethash "params" m)))
                               (and (hash-table-p p) (gethash "progressToken" p))))
                           msgs)))
      (ok (= (+ 1 4 200) (length msgs)) "every line decodes: none was cut by another")
      (ok (equal '(2 3 4 5) (sort (remove 1 (%ids msgs)) #'<)))
      (ok (every (lambda (token) (= 50 (count token tokens))) '(2 3 4 5))
          "each call's progress goes out under its own token"))))

(defun %exhaust (n)
  (declare (optimize (debug 2)) (notinline %exhaust))
  (1+ (%exhaust (1+ n))))

(deftest serve-stack-exhausting-tool-answers-32603
  (let ((server (%make-server "deep")))
    (%tool server "deep" (lambda (args) (declare (ignore args)) (%exhaust 0)))
    (%tool server "fast" (lambda (args) (declare (ignore args)) "fast"))
    (let* ((msgs (%serve-lines server (list (%initialize 1) (%call 2 "deep") (%call 3 "fast"))))
           (err (gethash "error" (%by-id msgs 2))))
      (ok (and err (eql rpc-protocol:+internal-error+ (gethash "code" err)))
          "-32603 for the call that exhausted the stack")
      (ok (equal "fast" (%text (%by-id msgs 3))) "the server lives on"))))

(defvar *request-context* nil)

(deftest serve-bindings-reach-handler-threads
  (let ((server (%make-server "bindings")))
    (%tool server "ctx" (lambda (args)
                          (declare (ignore args))
                          (princ-to-string *request-context*)))
    (let ((msgs (let ((*request-context* :bound))
                  (%serve-lines server (list (%initialize 1) (%call 2 "ctx"))
                                :bindings '(*request-context*)))))
      (ok (equal "BOUND" (%text (%by-id msgs 2))) ":bindings carries the serving thread's value"))))

;;; 0.5.0 (#12): one mcp-protocol 0.8.0 session per serve, dropped when the
;;; stream ends.

(deftest serve-runs-in-a-session-of-its-own
  (let ((server (%make-server "session"))
        (seen '())
        (lock (bt:make-lock)))
    (mcp-protocol:register-resource
     server (mcp-protocol:make-mcp-resource "memo://a" :name "a" :handler (lambda (uri) uri)))
    (%tool server "who" (lambda (args)
                          (declare (ignore args))
                          (bt:with-lock-held (lock)
                            (push mcp-protocol:*mcp-session* seen))
                          "ok"))
    (flet ((serve-once ()
             (%serve-lines server
                           (list (%initialize 1) (%initialized)
                                 (%request 2 "resources/subscribe"
                                           (mcp-protocol:json-object "uri" "memo://a"))
                                 (%request 3 "logging/setLevel"
                                           (mcp-protocol:json-object "level" "error"))
                                 (%call 4 "who")))))
      (let ((msgs (serve-once)))
        (ok (gethash "result" (%by-id msgs 2)) "subscribe answered")
        (ok (gethash "result" (%by-id msgs 3)) "setLevel answered"))
      (serve-once))
    (ok (= 2 (length seen)))
    (ok (every #'identity seen) "handlers run in a session, not the default one")
    (ok (not (equal (first seen) (second seen))) "each serve has its own session")
    (ok (every (lambda (s) (null (mcp-protocol:mcp-server-resource-subscriptions server s))) seen)
        "the session's subscriptions are gone after the stream ends")
    (ok (null (mcp-protocol:mcp-server-resource-subscriptions server nil))
        "the default session was not used")
    (ok (let ((mcp-protocol:*mcp-session* nil))
          (mcp-protocol:log-level-enabled-p server "info"))
        "setLevel did not reach the default session")))

;;; 0.7.0 (mcp-protocol#39): a 2025-11-25 client is sent the question

(defun %asking-tool (server)
  (%tool server "ask"
         (lambda (args)
           (declare (ignore args))
           (if (mcp-protocol:mcp-client-can-p "elicitation")
               (gethash "action" (mcp-protocol:request-elicitation
                                  (mcp-protocol:make-mcp-elicit-request "Sure?")))
               "nobody to ask")))
  server)

(defun %ask-over-pipes (dispatch elicitation-handler)
  "The text a legacy client gets from the asking tool, server and client over pipes."
  (multiple-value-bind (server-in client-out) (rpc-backend-stdio:make-stdio-pipe)
    (multiple-value-bind (client-in server-out) (rpc-backend-stdio:make-stdio-pipe)
      (let* ((server (%asking-tool (%make-server "asking")))
             (thread (bordeaux-threads:make-thread
                      (lambda ()
                        (mcp-protocol:backend-mcp-serve
                         (mcp-backend-stdio:make-stdio-mcp-backend) server
                         :input server-in :output server-out :dispatch dispatch))))
             (client (mcp-protocol:backend-mcp-connect
                      (mcp-backend-stdio:make-stdio-mcp-backend)
                      :input client-in :output client-out :era :legacy :probe t
                      :elicitation-handler elicitation-handler)))
        (unwind-protect
             (%tool-text (mcp-protocol:call-tool client "ask" nil :timeout 10))
          (mcp-backend-stdio:close-stdio-mcp-client client)
          (bordeaux-threads:join-thread thread))))))

(defun %accept (request)
  (declare (ignore request))
  (mcp-protocol:json-object "action" "accept"))

(deftest serve-asks-a-legacy-client
  (ok (equal "accept" (%ask-over-pipes :concurrent #'%accept)))
  (ok (equal "nobody to ask" (%ask-over-pipes :concurrent nil)))
  (ok (equal "nobody to ask" (%ask-over-pipes :reader #'%accept))
      "the reader is busy with the call, so an answer could not arrive"))
