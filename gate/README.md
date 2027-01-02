# gate

The tests in `engine/` run in one process and take their faults from a seed. The
scripts in this folder run the cluster on three Linux hosts, with a real network
and real disks. They kill a node, cut it off or cut the power, and check what
the cluster does.

The folder also has the tests of these scripts, which need no hosts. Everything
is bash over `ssh` and `scp`, with a little Python.

## Words

- **Gate**: a script that checks properties of the cluster and prints one
  verdict for each, such as `gate: verdict CQ.elect = pass`. It exits with 0
  only when every check that was expected has passed. One that did not run
  counts as not passed.
- **Red arm**: the same check over something broken on purpose, where it has to
  fail. It shows that the check can fail.
- **Rehearsal**: the same script with three folders of this machine in place of
  the hosts. It tests the script and says nothing about the engine.
- **Lab**: three hosts on one Linux machine, made by `lab.sh`. Each is a network
  namespace with its own addresses, firewall, ssh server, processes and home. The
  gates run on it as they are.
- **Three machines**: three virtual machines on one Linux machine, made by
  `machines.sh`. Each has its own kernel, memory, disk and clock, so its power can
  be cut.
- **Artifact** and **seal**: what `p1.sh`, `p2.sh` and `persist.sh` write in a run on
  the hosts, in a folder of `gate/out` with the name of the gate and the id of the
  run, and the file named `SEALED` that they add to it, with what each host is, the
  verdicts and the sum of each file.

## Gates

| Script | What it checks | Red arm |
|---|---|---|
| `checkquorum.sh` | a leader cut off from its majority steps down, the others elect a new one, and the old one comes back as a follower | nodes built without that check, whose leader stays |
| `readindex.sh` | a search is answered only after a majority confirms that the leader still leads | the leader is cut off, and the search is not answered, also when nothing makes that leader step down |
| `servicehealth.sh` | a leader that keeps its majority and whose answers do not reach the client gives up its place, ten times out of ten, five with one caller and five with a hundred at once; a client whose own network fails for a moment, once or twice in a row, takes the lead from nobody | the feature is off, and the client is never answered |
| `tls.sh` | a certificate from another CA is refused and its write is not in the cluster, a marked write cannot be read in the traffic between hosts, and nothing below TLS 1.3 is taken | the search for the mark has to find it in a channel that is not encrypted |
| `faithlog.sh` | the log of each replica has every acknowledged write and none that nobody made | copies of the log with a write added, removed or damaged |
| `omnibus.sh` | the cluster goes on serving after its leader is killed and after it is cut off, a node that was cut off for a minute counts again as soon as it is back, and then the state that is left is audited | the one of `readindex.sh`, which it runs |
| `p1.sh` | after thousands of upserts and deletes the index has exactly the live ids, finds each one, and keeps its recall | five changes to the source, each of which has to fail its own check |
| `p2.sh` | every acknowledged write is there after the three hosts lose power at once | a build that does not call fsync, which has to lose writes |
| `persist.sh` | the same of the single-node engine of `engine/persist`, with checkpoints under way: what it opens is the state of the operations it had acknowledged and no other | the engine without its barrier, which has to lose operations |

All of them run every week over three virtual machines of one computer. `p2.sh` and
`persist.sh` have run nowhere else yet; the others have also run over three machines
of a cloud. What the gates print is not in the repository. Each one begins with its
time, its commit and what each host is and runs, and ends with its verdicts.

A node can lose the lead for something that no gate did, when a host or its disk
stops for longer than the others wait for it. What a gate sees then says nothing of
what it checks. So the parts that kill the leader, cut it off or mute it, and the one
that watches a healthy one, are done again, a few times at most, and the gate prints
what the nodes said.

Eleven files are loaded by the others. `common.sh` has the hosts and the
functions that ask them something, `for-hosts.sh` how a program is built for
them, `verdicts.sh` how a gate keeps its verdicts and what it says at the end,
`cluster-common.sh` what the gates of a running cluster share, `seal.sh` how
`p1.sh`, `p2.sh` and `persist.sh` protect what a run writes, `power-cut.sh` how
the hosts lose power and how it is known that they did, `p2-common.sh` what the
gates of the power cut and `p2-preflight.sh` have to agree on, `cert-margin.sh`
the time that a certificate must have left, `environment.sh` a check of the
grep patterns of the script that loads it, `mutant.sh` the programs with one
line changed that some red arms need, and `hosts-common.sh` the three folders
that take the place of the hosts in the tests that run a gate whole.

## Running them on hosts

Three Linux hosts are needed, in one private network, with `ssh` open to this
machine and TCP ports 9401 and 9490 open between them, and for the red arm of
`p2.sh` also 9411 and 9500. The user needs `sudo` without a password. On the hosts,
`p2.sh` and `persist.sh` also need `python3`, and `tls.sh` needs `tcpdump`,
`openssl`, `nc`, `od` and `timeout`.

    export NAYLAMP_GATE_HOSTS=<public 1>,<public 2>,<public 3>
    export NAYLAMP_GATE_PRIVATE=<private 1>,<private 2>,<private 3>
    export NAYLAMP_GATE_KEY=<path of the ssh key>
    export NAYLAMP_GATE_USER=ubuntu    # the default
    export NAYLAMP_GATE_ARCH=arm64     # the default; amd64 is the other one

The two lists go in the order of the node ids: 1, 2 and 3. Then, from the root
of the repository, this runs every gate, one after another, and prints a table at
the end. It takes about an hour and a half, and `p1.sh` is an hour of it:

    ./gate/session.sh

With names after it, such as `./gate/session.sh p2 persist`, it runs those. It
removes what earlier runs left on the hosts. By hand it goes like this:

    ./gate/build.sh             # builds for the hosts, makes the certificates
    ./gate/deploy.sh            # copies them to ~/naylamp on each host
    ./gate/cluster.sh start
    ./gate/cluster.sh status    # until one node says role=leader

With the cluster running:

    ./gate/readindex.sh all
    ./gate/tls.sh all
    ./gate/servicehealth.sh all   # builds, deploys and removes the data
    ./gate/checkquorum.sh all
    ./gate/faithlog.sh            # removes the data, stops the cluster at the end

`omnibus.sh all` builds, deploys and starts the cluster by itself, and removes
the data of the three hosts. What it writes goes in a folder of its own,
`gate/out/omnibus-<run id>`, with a seal. `p1.sh all` uses no cluster: it runs
the tests of `engine/` on the hosts.

To cut a node off by hand, `./gate/partition.sh apply 2`, and
`./gate/partition.sh heal 2` to undo it. The client always runs on host 1.

### The power cut

`p2.sh all` restarts the three hosts with `echo b > /proc/sysrq-trigger`, twice,
and so does `persist.sh`. With `NAYLAMP_GATE_ROUND=2`, and any number after it,
`persist.sh` writes other operations. `p2-preflight.sh` looks at what can stop them
half way: `cold` at this machine, with a rehearsal, and `hot` at the hosts, which
it leaves with the cluster that `p2.sh` takes. `cold` needs `gh`, and the signature
of HEAD has to verify on this machine.

    ./gate/p2-preflight.sh cold
    ./gate/p2-preflight.sh hot
    ./gate/p2.sh all
    ./gate/persist.sh

### On one Linux machine

With KVM, three virtual machines run every gate, also the ones that cut the power:

    sudo ./gate/machines.sh up
    eval "$(./gate/machines.sh env)"  # the variables above, for these hosts
    ./gate/session.sh
    sudo ./gate/machines.sh down

They need `qemu-system-x86` or `qemu-system-arm`, `mmdebstrap` and 12 GB of memory.
Each loses its memory when it is restarted, like any machine, and what its kernel
had written to the disk stays. These kernels write nothing by the clock, so what no
program has synced is lost on a fast computer and on a slow one alike. The three
share that computer, so it says nothing about a real network. The workflow Power
does this once a week, and keeps what the hosts said for 90 days.

Without KVM there is the lab, for the gates that cut no power:

    sudo ./gate/lab.sh up
    eval "$(./gate/lab.sh env)"       # the variables above, for these hosts

After that, every gate but `p1.sh`, `p2.sh` and `persist.sh` runs as on three
machines. `sudo ./gate/lab.sh down` removes the hosts. `lab-test.sh` does all this by
itself.

The three share a kernel, a disk and a clock, so a run there says nothing about a
loss of power or about a real network. Every gate prints the boot id of each host,
and in the lab the three are the same.

### Without hosts

    NAYLAMP_P2_LOCAL=1 ./gate/p2.sh all

`NAYLAMP_P1_LOCAL=1` does the same for `p1.sh`, which still asks for the first
three variables: `127.0.0.1,127.0.0.1,127.0.0.1` for both lists, and any file
for the key.

## Tests of the scripts

| Script | What it tests | In CI |
|---|---|---|
| `verdicts-test.sh` | that a gate ends well only when it got to its end and every check that was expected passed | yes |
| `session-test.sh` | what `session.sh` runs, in what order, and how it ends when a gate fails | yes |
| `common_red.sh` | how the gates read a host that answers yes, answers no or does not answer | yes |
| `lab-test.sh` | every gate that cuts no power, whole, in the lab, one over what the other left, and then some of them over an engine with one line changed | yes |
| `p1-hosts-test.sh` | whole runs of `p1.sh` on three hosts that are folders of this machine, with the tests of the engine replaced by what they print | yes |
| `p2-hosts-test.sh` | whole sessions of `p2.sh` on three hosts that are folders of this machine, and what it says when a script or a host has a mistake | yes |
| `persist-test.sh` | whole runs of `persist.sh` on three hosts that are folders of this machine, and what it says when a host or the engine has a mistake | yes |
| `p2-parts-test.sh` | the functions of `p2.sh` that only a run on the hosts uses, one by one | yes |
| `seal-test.sh` | how a run seals what it wrote, and that a seal is never lost | yes |
| `clean-guard-test.sh` | that `make clean` keeps what is sealed and what is still running | yes |
| `cert-margin-test.sh` | that every script asks the certificates for the same time left | yes |
| `environment-test.sh` | that the scripts read the same on macOS and on Linux | yes |
| `order-guard-test.sh` | that three tests of the engine fail when the steps of a write change places | yes |
| `p2-guard-test.sh` | whole rehearsals of `p2.sh`, each with one mistake | yes |
| `p2-parts-sweep.sh` | `p2-parts-test.sh`, against one mistake at a time in `p2.sh` | no, it finds each mistake by its text, so a good change of that line would make it fail |
| `redrow-guard-test.sh` | that `p1.sh` tells an output that was cut short from a whole one | yes |

## When something fails

- No leader appears: port 9401 has to be open between the private addresses. The
  file `~/naylamp/logs/node.log` of each host says why a node did not start, which
  one it cannot reach, and which connection it refused and for what.
- The client gets no answer: port 9490 of host 1 has to be open to the other
  two. The same file says when a node cannot reach client 90.
- The log of a node says which connections and which frames it refused, of whom
  and why, but not every one: a line a minute at most for each address, and another
  for the frames. A node holds 512 connections, or fewer when `ulimit -Hn` says less
  than 576, and 16 of one address that have not shown their certificate. When there
  is no room left, one goes that has not shown it in half a second. One that has goes
  only when its peer has opened eight more.
- A node says that it `cannot take any connection for now`: the line ends with the
  error of the system. The computer may have no file left to open.
- The lead moves and nobody killed a node or cut it off: when a node stops leading,
  its log says why. `lost=quorum` is that a majority did not answer it, `lost=term`
  that another node stood for election at a higher term, and `lost=client` that
  clients do not hear it and hear another node, which only nodes with
  `-service-health` look at. The first two can be a disk: the others wait for their
  leader for ten to twenty ticks, which are one or two tenths of a second with the
  `-tick` that a node has by itself, and when a sync takes longer they elect another.
  No acknowledged write is lost. Where the disks are slow, or somebody else uses
  them, give every node a longer `-tick`, and the client the same one.
- The client gets no answer, and a node says that it leads: its answers may not reach
  the client, for example because of a firewall. With `-service-health` in every node
  and in the client, a leader that the client does not hear gives up its place, in
  about a second, to one that it does. When the client heard no node for a while,
  the leader gets that long once more first, because TCP can need it to bring the
  connection back. With a client that has just begun it takes nearly two seconds,
  because it has to open its connections. And when the last answer of the leader
  took long, it has more than twice that time besides, because it can be busy.
- `ssh` says permission denied: the file of the key needs `chmod 600`.
- The hosts do not answer after a restart: many providers give them another
  public address. The private ones stay.
- An operation that worked yesterday fails today: the certificates last 24
  hours. Run `build.sh` and `deploy.sh`, and start the cluster again.

`gate/out` is ignored by git. `make clean` empties it except for the
certificates, the logs at its first level and the artifacts with a seal. It
refuses to run while an artifact has none or a run is still writing.
