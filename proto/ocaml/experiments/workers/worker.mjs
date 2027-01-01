import { ready } from "./host.mjs";
import "./rana.js";
import source from "./app.rana.txt";

const run = (await ready)(source);

export default {
  fetch() {
    try {
      return new Response(run());
    } catch (e) {
      console.error(e);
      return new Response("error\n", { status: 500 });
    }
  },
};
