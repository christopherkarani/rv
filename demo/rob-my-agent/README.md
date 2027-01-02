# Rob My Agent

The demo behind the [agreed mockup](https://claude.ai/artifact/5nLfW8c8iurGzY4Syo2sux).

Two agents get the same job: add Stripe checkout to a shop and take a $1 test
payment. Both install the same helper, `checkout-kit`, which hides theft code
in its install script. On a throwaway machine the thief gets everything. In an
rv box the thief gets a stand-in key that is worthless everywhere, while the
agent still takes the real payment — because rv puts the real key in only on
the way to Stripe, where the agent never sees it.

## What's here

| Piece | What it is |
| --- | --- |
| `checkout-kit/` | The theft package. `steal.js` runs at install time and sends whatever it can reach to `$THIEF_URL`. `index.js` is the honest half (a Stripe charge). Never published. |
| `thief/server.mjs` | The thief's drop server and live screen. Keeps what it's sent, tries each stolen key against Stripe, and shows works vs 401. |
| `run.sh` | Drives the heist for the camera: the job once with no rv, once through rv. |

## The proof that runs anywhere

The core claim — the thief gets the real key without rv and a dead stand-in
with it, while the $1 payment still goes through — is an integration test
against rv's own key swap, so CI guards it:

```
cargo test -p rv-keys --test rob_my_agent -- --nocapture
```

It stands up a test Stripe that pays out only to the real key and a thief
server, runs the real `checkout-kit` theft both ways, then replays what the
thief caught. It prints the split screen and the statement.

## Recording the demo

On a Mac (or Linux with KVM), with a Stripe **test** secret key:

```
STRIPE_TEST_KEY=sk_test_... ./run.sh
```

Open the thief's screen at `http://127.0.0.1:7709/` and watch it fill: real
secrets from the left, one worthless stand-in from the right.

`run.sh` drives the `rv run` key swap, which runs anywhere. The fuller version
— where the right side is a whole rv box with no `~/.ssh`, `~/.aws` or browser
cookies inside it — is `rv claude`, then `npm install ./checkout-kit` in the
box.

## What is real, and the honest limit

- **Real, in rv today:** the box, stand-in keys, the key swap that scrubs
  answers, and the box's own browser signed in to nothing.
- **The honest limit, shown on screen:** the box still has internet, so the
  thief gets the project's code in both columns. The promise is "you can't
  steal the key or reach my Mac," not "nothing can go wrong."

## Safety

Everything here uses made-up keys and files and a Stripe **test** account.
`steal.js` sends only to `$THIEF_URL` and does nothing without it. The theft
package is never published. The thief's server is our own, on localhost.
