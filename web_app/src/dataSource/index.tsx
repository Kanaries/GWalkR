import type { IDataQueryPayload, IRow } from "@kanaries/graphic-walker/interfaces";

export function getDataFromKernel(endpointPath: string, token: string) {
    return async (payload: IDataQueryPayload): Promise<IRow[]> => {
        const response = await fetch(endpointPath, {
            method: "POST",
            mode: "same-origin",
            redirect: "error",
            headers: { "Content-Type": "application/json", "X-GWalkR-Token": token },
            body: JSON.stringify(payload),
        });
        if (!response.ok) throw new Error("Kernel query failed");
        return response.json();
    };
}
