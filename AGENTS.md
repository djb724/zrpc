This project is a library for a zig port of the Typescript Library, trpc.

Also includes validation structures and functions similar to zod.

Built in pure zig.

src/root.zig is the module that a library consumer would import and should mostly contain reexports from other parts of the library
`examples/` can be used for examples demonstrating core parts of the library. These should be ephemeral. Favor deleting examples over maintaining them.
`src/main.zig` is outside the scope for you.

For zig coding practices: read `docs/PRACTICES.md`
For testing practices: read `docs/TESTING.md`

TODO.md is not for you
