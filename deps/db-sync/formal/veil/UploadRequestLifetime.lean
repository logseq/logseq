import Veil

/- An upload has two entries. The server can journal the first and
   permanently reject the second. A pull may commit the accepted prefix
   before the reject is processed. The socket can also begin closing
   after a timeout, while the request still owns the upload slot. -/
veil module UploadRequestLifetime

immutable individual keepRequestEntries : Bool
immutable individual holdUntilClosed : Bool

individual socketOpen : Bool
individual closing : Bool
individual sent : Bool
individual request : Bool
individual knowsEntries : Bool
individual acceptedPrefix : Bool
individual coveredPrefix : Bool
individual rejected : Bool
individual failedTail : Bool
individual uploadedWhileClosing : Bool

after_init {
  socketOpen := true
  closing := false
  sent := false
  request := false
  knowsEntries := false
  acceptedPrefix := false
  coveredPrefix := false
  rejected := false
  failedTail := false
  uploadedWhileClosing := false
}

action upload {
  require socketOpen && !request && !rejected
  sent := true
  request := true
  knowsEntries := true
  uploadedWhileClosing := uploadedWhileClosing || closing
}

action acceptPrefix {
  require sent && !acceptedPrefix
  acceptedPrefix := true
}

action pullPrefix {
  require socketOpen && acceptedPrefix && !coveredPrefix
  coveredPrefix := true
  if !keepRequestEntries then
    knowsEntries := false
}

action permanentReject {
  require socketOpen && acceptedPrefix && request && !closing
  rejected := true
  failedTail := knowsEntries
  request := false
  knowsEntries := false
}

action timeout {
  require socketOpen && request && !closing
  closing := true
  request := holdUntilClosed
  knowsEntries := knowsEntries && holdUntilClosed
}

action closeSocket {
  require socketOpen && closing
  socketOpen := false
  closing := false
  request := false
  knowsEntries := false
}

safety [the_permanent_reject_identifies_the_tail] rejected → failedTail
safety [closing_holds_the_upload_slot] !uploadedWhileClosing
safety [closing_does_not_retire_the_outbox_tail] closing → !failedTail

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { keepRequestEntries := false, holdUntilClosed := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { keepRequestEntries := true, holdUntilClosed := false } (sequential := true)

#model_check interpreted {} { keepRequestEntries := true, holdUntilClosed := true } (sequential := true)

-- Run the interleaving through the same transitions used by model_check.
def rejectsTailAfterPull : Bool :=
  let options : Theory := { keepRequestEntries := true, holdUntilClosed := true }
  let system := enumerableTransitionSystem options
  let schedule := [Label.upload, .acceptPrefix, .pullPrefix, .permanentReject]
  let result := system.initStates.head?.bind fun initial =>
    schedule.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) initial
  result.any fun final => final.coveredPrefix && final.failedTail && !final.request

#guard rejectsTailAfterPull

end UploadRequestLifetime
