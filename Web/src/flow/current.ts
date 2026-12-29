// Module state: the demo and the river are far apart in the tree and neither draws the other.

let receiving = false;
export const setReceiving = (now: boolean) => {
  receiving = now;
};
export const isReceiving = () => receiving;
