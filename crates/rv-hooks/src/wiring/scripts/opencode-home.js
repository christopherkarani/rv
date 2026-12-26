// The models that the person's own agents use outside this box. One that is
// not to be had here stays out: an agent that asks for it would not run.
async function setup(context) {
  const wanted = Object.entries(OUTSIDE.agents);
  if (wanted.length === 0) return;
  const answer = await context.model.list();
  const known = answer.data ?? answer;
  await context.agent.transform((agents) => {
    for (const [name, { providerID, id, variant }] of wanted) {
      const model = known.find((one) => one.providerID === providerID && one.id === id);
      const agent = agents.get(name);
      if (!model || !agent || agent.model) continue;
      const has = model.variants?.some((one) => one.id === variant);
      agents.update(name, (agent) => {
        agent.model = has ? { providerID, id, variant } : { providerID, id };
      });
    }
  });
}

export default { id: "rv-home", setup };
