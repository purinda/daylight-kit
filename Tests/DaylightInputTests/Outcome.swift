import DaylightInput
import Foundation

/// The bytes of the message `make` returns, or the error it throws.
func outcome(_ make: () throws(InputMessageError) -> InputMessage) -> Result<Data, InputMessageError> {
    do throws(InputMessageError) { return .success(try make().bytes) } catch { return .failure(error) }
}

/// The bytes of each message `make` returns, or the error it throws.
func outcome(_ make: () throws(InputMessageError) -> [InputMessage]) -> Result<[Data], InputMessageError> {
    do throws(InputMessageError) { return .success(try make().map(\.bytes)) } catch { return .failure(error) }
}
