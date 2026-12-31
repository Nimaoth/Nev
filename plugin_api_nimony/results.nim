import std/assertions

type
  Result*[T, E] = object
    case oResultPrivate*: bool
    of false:
      eResultPrivate*: E
    of true:
      vResultPrivate*: T

func ok*[T, E](_: typedesc[Result[T, E]], value: sink T): Result[T, E] =
  Result[T, E](oResultPrivate: true, vResultPrivate: value)

func err*[T, E](_: typedesc[Result[T, E]], error: sink E): Result[T, E] =
  Result[T, E](oResultPrivate: false, eResultPrivate: error)

func isOk*[T, E](self: Result[T, E]): bool =
  self.oResultPrivate

func isErr*[T, E](self: Result[T, E]): bool =
  not self.oResultPrivate

func value*[T, E](self: Result[T, E]): T =
  case self.oResultPrivate
  of true:
    self.vResultPrivate
  of false:
    assert false, "Result has no value"

func takeValue*[T, E](self: sink Result[T, E]): T =
  case self.oResultPrivate
  of true:
    self.vResultPrivate
  of false:
    assert false, "Result has no value"

func error*[T, E](self: Result[T, E]): E =
  case self.oResultPrivate
  of false:
    self.eResultPrivate
  of true:
    assert false, "Result has no error"

func get*[T, E](self: Result[T, E]): T =
  self.value()

func `[]`*[T, E](self: Result[T, E]): T =
  self.value()
