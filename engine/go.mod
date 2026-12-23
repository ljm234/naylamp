module naylamp/engine

go 1.26

// In a workspace this line is not read. The toolchain line of ../go.work is the
// one in force, and a new version goes there first. This one is kept level with
// it for whoever builds the module on its own, with GOWORK=off.
toolchain go1.26.10
