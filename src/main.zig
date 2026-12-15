const std = @import("std");
const Io = std.Io;

const zrpc = @import("zrpc");

pub fn main(init: std.process.Init) !void {
    _ = init;

    const router: Router = .init(struct {
        listUsers: Procedure(.{
                input: _,
                context: _,
                query / 
            })
        createUser: Procedure(),
    });

    const client = router.createZrpcClient();

    
}
