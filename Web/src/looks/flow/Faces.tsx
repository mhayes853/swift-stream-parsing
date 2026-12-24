import { useEffect, useState } from "react";
import { DEFAULT_FACE, FACES, FACE_KEY, type FaceId, chooseFace } from "./face";

const stored = () => {
  try {
    return localStorage.getItem(FACE_KEY);
  } catch {
    return null;
  }
};

/**
 * The display typeface, while it is being chosen: a control at the foot of the window that sets
 * `data-face` on the document. The default sets nothing. When one is chosen this goes, with the
 * other faces.
 */
export function Faces() {
  const [face, setFace] = useState<FaceId>(() => chooseFace(window.location.search, stored()));
  useEffect(() => {
    const root = document.documentElement;
    if (face === DEFAULT_FACE) delete root.dataset.face;
    else root.dataset.face = face;
    return () => {
      delete root.dataset.face;
    };
  }, [face]);
  const choose = (next: FaceId) => {
    setFace(next);
    try {
      localStorage.setItem(FACE_KEY, next);
    } catch {
      // Private browsing: the choice lasts for the visit.
    }
  };
  return (
    <div className="flow-faces" role="group" aria-label="Display typeface">
      <span aria-hidden="true">Type</span>
      {FACES.map(({ id, name }) => (
        <button key={id} aria-pressed={id === face} onClick={() => choose(id)}>
          {name}
        </button>
      ))}
    </div>
  );
}
