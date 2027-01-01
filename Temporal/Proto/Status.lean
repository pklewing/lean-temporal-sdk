module

public import Temporal.Proto.Generated
meta import Protobuf.Notation

/-!
# `google.rpc.Status`

The gRPC status details (`RpcError.details`). Not in the generated protos
(Temporal's protos only use it in comments); declared here by hand with the
same notation the generator writes.
-/

public section

open Protobuf Encoding
open scoped Protobuf.Notation

message «google».«rpc».«Status» {
  «int32» «code» = 1;
  «string» «message» = 2;
  repeated «google».«protobuf».«Any» «details» = 3;
}

end
