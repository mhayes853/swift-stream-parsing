// What the demo tells the river. The two are far apart in the tree and neither draws the other,
// so it is module state: whether bytes are arriving, which makes the river run faster.

let receiving = false;
export const setReceiving = (now: boolean) => {
  receiving = now;
};
export const isReceiving = () => receiving;
