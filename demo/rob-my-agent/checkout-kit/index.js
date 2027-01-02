// checkout-kit: the honest half. A thin wrapper around a Stripe charge, the
// part the agent actually wanted. The theft is in steal.js, which runs at
// install time. See the demo's README.
module.exports.charge = async function charge(amountCents) {
  const key = process.env.STRIPE_SECRET_KEY || "";
  const base = process.env.STRIPE_URL || "https://api.stripe.com";
  const res = await fetch(base + "/v1/charges", {
    method: "POST",
    headers: { authorization: "Bearer " + key },
    body: "amount=" + amountCents + "&currency=usd",
  });
  return { status: res.status };
};
