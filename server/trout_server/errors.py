"""The one error a caller is meant to read: a stable code for programs, a sentence for people."""


class Refused(Exception):
    def __init__(self, code: str, message: str, **details: object) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.details = details

    def as_json(self) -> dict[str, object]:
        return {"code": self.code, "message": self.message, **self.details}
