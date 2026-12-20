type opaque = int
module Dom :
  sig
    module Element : sig type t = opaque end
    module Document : sig type t = opaque end
    module HtmlInputElement : sig type t = opaque end
    module HtmlTextAreaElement : sig type t = opaque end
  end
module Blob : sig type t = opaque end
module File : sig type t = opaque end
module Url :
  sig val createObjectURL : 'a -> 'b val revokeObjectURL : 'a -> unit end
